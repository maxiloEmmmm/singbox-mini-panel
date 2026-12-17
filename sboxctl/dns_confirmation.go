package main

import (
	"context"
	"strings"
	"time"
)

// dnsCheckDomain 是唯一强制使用远程无缓存解析的域名。
const dnsCheckDomain = "www.cloudflare.com"

// noteDNSError 合并普通失败，验证域名自身失败只交给选路调度器。
// 示例：执行期间任意多个 A、AAAA 错误 -> 最多留下一轮待处理。
func (r *GroupRuntime) noteDNSError(payload string) {
	_, tail, ok := strings.Cut(payload, "dns: exchange failed for ")
	if !ok {
		return
	}
	name, _, ok := strings.Cut(tail, " IN ")
	if !ok || name == "" {
		return
	}
	ch := r.dnsPending
	if strings.EqualFold(strings.TrimSuffix(name, "."), dnsCheckDomain) {
		ch = r.dnsFailed
	}
	select {
	case ch <- struct{}{}:
	default:
	}
}

// dnsTarget 只跟踪 remote-dns 实际使用的动态组。
// 示例：current -> group-main -> static-primary，手选直出没有组可切。
func (s *groupScheduler) dnsTarget() (*probeGroup, string) {
	if !s.ready() {
		return nil, ""
	}
	sel, err := s.app.ClashSelectorNow(defaultCurrentSelector)
	if err != nil {
		return nil, ""
	}
	for _, g := range s.groups {
		if sel != g.selector {
			continue
		}
		tag, err := s.app.ClashSelectorNow(sel)
		if err == nil && memberForTag(g.config, g.tags, tag) != "" {
			return g, tag
		}
	}
	return nil, ""
}

// checkDNS 只做一次查询，工作协程不持有组状态。
// 示例：业务域名超时 -> 通过当前内核请求一次 CF 的真实 A 记录。
func checkDNS(ctx context.Context, inbound InboundConfig) <-chan error {
	result := make(chan error, 1)
	go func() {
		// 留给内核完整的 10 秒 DNS 超时。在协程返回之前不允许下一个查询进入。
		deadline, cancel := context.WithTimeout(ctx, 12*time.Second)
		defer cancel()
		result <- queryCheckDomain(deadline, inbound)
	}()
	return result
}

// reviewDNS 将失败提示交给已有的同轮主备复核。示例：换过出口的旧查询 -> 丢弃。
func (s *groupScheduler) reviewDNS(ctx context.Context, expected *probeGroup, previous string) {
	g, tag := s.dnsTarget()
	if g == nil || (expected != nil && (g != expected || tag != previous)) {
		return
	}
	// 复用在途的快速复核，不让业务日志的时间退避吞掉下一轮新证据。
	if b := g.batch; b != nil && b.round == 0 && g.tags[b.current] == tag {
		return
	}
	s.app.Logger.Warn("DNS 复核触发出口检测 group=%s", g.config.Key)
	s.start(ctx, tag, 0)
}
