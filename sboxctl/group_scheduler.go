package main

import (
	"context"
	"errors"
	"os/exec"
	"time"
)

// groupScheduler 单独拥有探测、切换与结果提交权，工作协程只返回测量结果。
type groupScheduler struct {
	// inbound 跟随内核代次更新，验证时复用同一 DNS 入站。
	inbound InboundConfig
	// app 提供配置、日志以及 Clash API。
	app *App
	// process 标记当前内核代次。
	process *exec.Cmd
	// groups 保留已引用的动态组与实际标签。
	groups map[string]*probeGroup
	// flights 按出站共享在途请求。
	flights map[string]*probeFlight
	// completed 将网络结果交给唯一决策者。
	completed chan *probeFlight
	// backoff 按节点合并突发业务错误。
	backoff map[string]probeBackoff
}

// probeBackoff 保存单个出站的告警退避。
type probeBackoff struct {
	// last 为最近一次接受告警的时间。
	last time.Time
	// step 是下次所用的间隔下标。
	step int
}

// RunDynamicGroupProber 处理所有选路事件。示例：巡检期间手动探测 -> 复用同一在途请求。
func (a *App) RunDynamicGroupProber(ctx context.Context) {
	s := groupScheduler{app: a, flights: make(map[string]*probeFlight), completed: make(chan *probeFlight), backoff: make(map[string]probeBackoff)}
	started := time.Now()
	round := 0
	timer := time.NewTimer(groupProbeDelays[0])
	defer timer.Stop()
	recoverPrimary := time.NewTicker(groupProbeDelays[0])
	defer recoverPrimary.Stop()
	pending := a.GroupRuntime.dnsPending
	var checked <-chan error
	var reviewAfter <-chan time.Time
	var target *probeGroup
	var outbound string
	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
			s.start(ctx, "", round+1)
			round++
			if round == len(groupProbeDelays) {
				round = 0
				started = started.Add(defaultGroupProbeCycle)
				timer.Reset(time.Until(started.Add(groupProbeDelays[0])))
				clear(s.backoff)
			} else {
				timer.Reset(groupProbeDelays[round])
			}
		case <-a.GroupRuntime.reload:
			s.groups = nil
			s.start(ctx, "", 1)
		case <-recoverPrimary.C:
			if s.process != nil && s.process != a.probeProcess() {
				s.start(ctx, "", 1)
			} else if s.process != nil {
				for _, g := range s.groups {
					if g.recovering {
						s.measure(ctx, g.tags[g.config.Primary])
					}
				}
			}
		case <-pending:
			target, outbound = s.dnsTarget()
			if target != nil {
				// 暂停接收直到本轮返回。新事件只能填满原通道的一个槽位。
				pending = nil
				checked = checkDNS(ctx, s.inbound)
				reviewAfter = time.After(time.Millisecond * defaultProbeTimeoutMS)
			}
		case <-reviewAfter:
			// 允许先复核节点，保留在途查询的所有权，防止超时后多轮重叠。
			reviewAfter = nil
			a.Logger.Warn("DNS 二次验证超时")
			s.reviewDNS(ctx, target, outbound)
		case err := <-checked:
			checked = nil
			pending = a.GroupRuntime.dnsPending
			if ctx.Err() != nil {
				return
			}
			if reviewAfter != nil {
				if err == nil {
					a.Logger.Info("DNS 二次验证通过")
				} else {
					a.Logger.Warn("DNS 二次验证失败 err=%v", err)
					s.reviewDNS(ctx, target, outbound)
				}
			}
			reviewAfter = nil
			target = nil
			outbound = ""
		case <-a.GroupRuntime.dnsFailed:
			s.reviewDNS(ctx, nil, "")
		case tag := <-a.GroupRuntime.alerts:
			if s.accept(tag, time.Now()) {
				s.start(ctx, tag, 0)
			}
		case req := <-a.GroupRuntime.manual:
			if !s.ready() {
				req.reply <- probeResult{err: errors.New("sing-box 不可用")}
				continue
			}
			f := s.measure(ctx, req.tag)
			f.replies = append(f.replies, req.reply)
		case f := <-s.completed:
			if ctx.Err() != nil {
				return
			}
			s.complete(ctx, f)
		}
	}
}

// ready 为当前进程解析一次组快照。示例：重载后换 PID -> 清空旧批次。
func (s *groupScheduler) ready() bool {
	process := s.app.probeProcess()
	if process == nil {
		return false
	}
	if s.process == process && s.groups != nil {
		return true
	}
	cfg, err := s.app.LoadConfig()
	if err != nil || !ServiceEnabled(cfg) {
		return false
	}
	tags, err := s.app.resolveMemberTagMap(&cfg, true)
	if err != nil {
		s.app.Logger.Warn("动态组解析成员失败 err=%v", err)
		return false
	}
	s.process = process
	s.inbound = cfg.Inbound
	s.groups = make(map[string]*probeGroup)
	clear(s.backoff)
	for _, group := range referencedDynamicGroups(cfg) {
		s.groups[group.Key] = &probeGroup{config: group, tags: GroupMemberTags(group, tags), selector: RuntimeBackendTag("group", group.Key)}
	}
	return true
}

// start 复核真实选中节点。示例：两个组共用发生异常的 A -> 都检查各自的备选。
func (s *groupScheduler) start(ctx context.Context, failed string, round int) {
	if !s.ready() {
		return
	}
	for _, g := range s.groups {
		if failed != "" && memberForTag(g.config, g.tags, failed) == "" {
			continue
		}
		current, err := s.app.ClashSelectorNow(g.selector)
		if err != nil || current == "" || failed != "" && current != failed {
			continue
		}
		member := memberForTag(g.config, g.tags, current)
		if member == "" {
			continue
		}
		if failed != "" {
			s.app.Logger.Warn("动态组快速复核 group=%s tag=%s", g.config.Key, failed)
		}
		s.app.GroupRuntime.observe(g.config.Key, member, current)
		g.recovering = g.hasPrimary() && member != g.config.Primary
		g.begin(s, ctx, member, round)
	}
}

// complete 只提交当前进程的样本。示例：旧代次的成功回包 -> 丢弃。
func (s *groupScheduler) complete(ctx context.Context, f *probeFlight) {
	result := f.result
	if f.process == s.process && f.process == s.app.probeProcess() {
		for _, g := range s.groups {
			member := memberForTag(g.config, g.tags, f.tag)
			if member != "" {
				g.consume(s, ctx, member, f)
			}
		}
	} else {
		result = probeResult{err: errors.New("探测期间内核已更换")}
	}
	if s.flights[f.tag] == f {
		delete(s.flights, f.tag)
	}
	for _, ch := range f.replies {
		ch <- result
	}
}

// accept 限制同一节点触发频率。示例：A 刚超时 -> B 的告警仍可立即处理。
func (s *groupScheduler) accept(tag string, now time.Time) bool {
	state := s.backoff[tag]
	elapsed := now.Sub(state.last)
	if elapsed > time.Minute {
		state.step = 0
	}
	if elapsed < logTriggerBackoffDelays[state.step] {
		return false
	}
	if !state.last.IsZero() && elapsed <= time.Minute {
		state.step = min(state.step+1, len(logTriggerBackoffDelays)-1)
	}
	state.last = now
	s.backoff[tag] = state
	return true
}

// probeProcess 获取当前核心实例。示例：面板重启 -> 旧批次不能再提交。
func (a *App) probeProcess() *exec.Cmd {
	a.SingBoxMutex.Lock()
	defer a.SingBoxMutex.Unlock()
	return a.SingBoxCmd
}

// memberForTag 反查实际出口对应的配置项。示例：static-a -> static.a。
func memberForTag(group DynamicGroupConfig, tags map[string]string, tag string) string {
	for _, member := range group.Members {
		if tags[member] == tag {
			return member
		}
	}
	return ""
}
