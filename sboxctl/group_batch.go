package main

import (
	"context"
	"errors"
)

// probeGroup 绑定一个内核代次内的动态组及其成员。
type probeGroup struct {
	// config 是本代次的组定义。
	config DynamicGroupConfig
	// tags 将面板成员引用映射为实际出站。
	tags map[string]string
	// selector 是这个组的 Clash 标签。
	selector string
	// recovering 只在备节点接管期间触发主节点复测。
	recovering bool
	// scores 只记录成功或得到同轮对照的结果，不用全组故障惩罚个别节点。
	scores map[string][]GroupProbeRecord
	// batch 是唯一可以决定组切换的本轮采样。
	batch *probeBatch
}

// probeBatch 在一个实际选择快照下收集结果，不用历史成绩判定当前可用性。
type probeBatch struct {
	// current 是开始时由 Clash 确认的出口。
	current string
	// round 表示巡检轮次，0 表示业务触发。
	round int
	// pending 按当前出口、首选备选、其余成员排序。
	pending []string
	// running 用请求标识排除被替换的结果。
	running map[string]*probeFlight
	// results 只含本轮已完成的测量。
	results map[string]probeResult
}

// hasPrimary 判断可回切的主备组。示例：主节点已从订阅移除 -> 不触发回切。
func (g *probeGroup) hasPrimary() bool {
	return g.config.Mode == dynamicGroupModePrimaryBackup && g.config.Primary != "" && g.tags[g.config.Primary] != ""
}

// begin 固定本轮的选择快照。示例：当前 B，主 A -> 先测 B 与 A。
func (g *probeGroup) begin(s *groupScheduler, ctx context.Context, current string, round int) {
	var pending []string
	for _, member := range g.config.Members {
		if member != current && g.tags[member] != "" {
			pending = append(pending, member)
		}
	}
	best := EvaluateGroupBest(pending, g.scores)
	if g.hasPrimary() && current != g.config.Primary {
		best = g.config.Primary
	}
	for i, member := range pending {
		if member == best {
			pending[0], pending[i] = pending[i], pending[0]
			break
		}
	}
	g.batch = &probeBatch{current: current, round: round, pending: append([]string{current}, pending...), running: make(map[string]*probeFlight), results: make(map[string]probeResult)}
	g.advance(s, ctx)
}

// advance 每组最多同时测两个候选。示例：第一个备选超时 -> 接着测下一个。
func (g *probeGroup) advance(s *groupScheduler, ctx context.Context) {
	b := g.batch
	for len(b.running) < 2 && len(b.pending) > 0 {
		member := b.pending[0]
		b.pending = b.pending[1:]
		if _, seen := b.results[member]; !seen {
			b.running[member] = s.measure(ctx, g.tags[member])
		}
	}
}

// consume 在定时、手动和告警路径间共享真实样本。示例：主节点测通 -> 立刻尝试回主。
func (g *probeGroup) consume(s *groupScheduler, ctx context.Context, member string, f *probeFlight) {
	a := s.app
	b := g.batch
	result := f.result
	primary := g.hasPrimary() && member == g.config.Primary
	enrolled := b != nil && b.running[member] == f
	manual := len(f.replies) > 0
	if !enrolled && !manual && !primary {
		return
	}
	round := 0
	if enrolled {
		round = b.round
		delete(b.running, member)
	}
	if result.record.OK || errors.Is(result.err, errProbePath) {
		a.GroupRuntime.AppendProbe(g.config.Key, member, result.record)
	}
	if result.record.OK {
		g.score(member, result.record)
		a.Logger.Info("动态组探测 group=%s member=%s round=%d ok=true delay=%d", g.config.Key, member, round, result.record.DelayMS)
		if primary {
			// 任何入口的新鲜主节点成功都优先于旧批次，切换前再读真实 selector。
			if g.selectMember(s, "", member, round) {
				g.recovering = false
			}
			if b != nil && b.current != member {
				g.batch = nil
				return
			}
		}
	} else {
		a.Logger.Warn("动态组探测 group=%s member=%s round=%d err=%v", g.config.Key, member, round, result.err)
	}
	if !enrolled {
		// 主动测到当前路径故障时，用同一个失败样本启动备选对照。
		if manual && errors.Is(result.err, errProbePath) && b == nil {
			now, err := a.ClashSelectorNow(g.selector)
			if err != nil || now != f.tag {
				return
			}
			g.begin(s, ctx, member, 0)
			b = g.batch
			delete(b.running, member)
		} else if b == nil || !manual && !primary {
			return
		}
	}
	b.results[member] = result
	g.evaluate(s, ctx)
}

// evaluate 使用同轮成功作对照。示例：A 超时、B 通过 -> 切 B，均超时 -> 不切不扣分。
func (g *probeGroup) evaluate(s *groupScheduler, ctx context.Context) {
	b := g.batch
	current, measured := b.results[b.current]
	var available []string
	for _, m := range g.config.Members {
		if b.results[m].record.OK {
			available = append(available, m)
		}
	}
	if measured && errors.Is(current.err, errProbePath) && len(available) > 0 {
		g.score(b.current, current.record)
		next := EvaluateGroupBest(available, g.scores)
		if next != "" {
			g.selectMember(s, b.current, next, b.round)
			g.batch = nil
			return
		}
	}
	if b.round == 0 && measured && (current.record.OK || !errors.Is(current.err, errProbePath)) {
		g.batch = nil
		return
	}
	g.advance(s, ctx)
	if len(b.running) > 0 {
		return
	}
	g.batch = nil
	if len(available) == 0 || !measured {
		return
	}
	// 故障原因不明确时不降低成员评分，运行中的健康动态组仅在完整巡检后择优。
	if !g.hasPrimary() && current.record.OK && b.round == len(groupProbeDelays) {
		next := EvaluateGroupBest(available, g.scores)
		if next != "" {
			g.selectMember(s, b.current, next, b.round)
		}
	}
}

// selectMember 仅在实际出口仍匹配且目标已实测通过时提交。示例：Frank 恢复 -> 备节点立即让位。
func (g *probeGroup) selectMember(s *groupScheduler, expected, next string, round int) bool {
	a := s.app
	tag := g.tags[next]
	current, err := a.ClashSelectorNow(g.selector)
	if err != nil || tag == "" || memberForTag(g.config, g.tags, current) == "" || s.process != a.probeProcess() {
		return false
	}
	if current != tag {
		if expected != "" && g.tags[expected] != current {
			return false
		}
		if err = a.SwitchSelectorOutbound(g.selector, tag); err != nil {
			a.Logger.Warn("动态组切换失败 group=%s err=%v", g.config.Key, err)
			return false
		}
		a.Logger.Info("动态组切换 group=%s from=%s member=%s round=%d", g.config.Key, memberForTag(g.config, g.tags, current), next, round)
	}
	g.recovering = g.hasPrimary() && next != g.config.Primary
	a.GroupRuntime.SetBest(g.config.Key, next, tag)
	return true
}

// score 维护封闭的三次评分窗口。示例：全组离线 -> 只更新面板观测，不改评分。
func (g *probeGroup) score(member string, record GroupProbeRecord) {
	if g.scores == nil {
		g.scores = make(map[string][]GroupProbeRecord)
	}
	history := append(g.scores[member], record)
	g.scores[member] = history[max(0, len(history)-3):]
}
