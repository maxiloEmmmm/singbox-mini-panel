package main

import (
	"context"
	"errors"
	"os/exec"
	"time"
)

// manualProbe 只传递默认目标的请求，响应带缓冲，浏览器退出不会阻塞调度器。
type manualProbe struct {
	// tag 是实际出站标签。
	tag string
	// reply 在调度器处理完本次样本后收到结果。
	reply chan probeResult
}

// probeResult 保存一次独立测量。失败原因与是否能切换分开判断。
type probeResult struct {
	// record 是面板与组共同使用的延迟和采样时间。
	record GroupProbeRecord
	// err 保留可归类的原始错误。
	err error
}

// probeFlight 表示一个内核实例中同一节点的在途测量。
type probeFlight struct {
	// process 用来排除上个内核实例的完成事件。
	process *exec.Cmd
	// tag 是本次测量的节点。
	tag string
	// replies 只由调度器维护，手动请求共用同一结果。
	replies []chan probeResult
	// result 由探测协程填写后通过完成通道交接。
	result probeResult
}

// probeNode 让手动探测和组共享一次真实测量。示例：手动测主节点成功 -> 同步回主。
func (a *App) probeNode(ctx context.Context, tag, target string) (int, error) {
	tag = SanitizeTag(tag)
	if tag == "" {
		return 0, errors.New("探测 tag 为空")
	}
	target, err := NormalizeProbeURL(target)
	if err != nil {
		return 0, err
	}
	// 自定义 URL 和独立 web 模式仅用于诊断，不影响默认目标的选路。
	if target != defaultProbeURL || a.probeProcess() == nil {
		return requestClashDelay(ctx, delayClient, delayEndpoint(tag, target))
	}
	req := manualProbe{tag: tag, reply: make(chan probeResult, 1)}
	select {
	case a.GroupRuntime.manual <- req:
	case <-ctx.Done():
		return 0, ctx.Err()
	}
	select {
	case result := <-req.reply:
		return result.record.DelayMS, result.err
	case <-ctx.Done():
		return 0, ctx.Err()
	}
}

// measure 是默认目标的唯一入口。示例：主组与分流组同时测 A -> 共用同一个请求。
func (s *groupScheduler) measure(ctx context.Context, tag string) *probeFlight {
	if f := s.flights[tag]; f != nil && f.process == s.process {
		return f
	}
	f := &probeFlight{tag: tag, process: s.process}
	s.flights[tag] = f
	go f.run(ctx, s.completed)
	return f
}

// run 发起一次延迟请求。示例：两秒未响应 -> 返回超时且不二次采样。
func (f *probeFlight) run(ctx context.Context, out chan<- *probeFlight) {
	delay, err := requestClashDelay(ctx, delayClient, delayEndpoint(f.tag, defaultProbeURL))
	record := GroupProbeRecord{At: time.Now().Format(time.RFC3339Nano), OK: err == nil, DelayMS: delay}
	if err != nil {
		record.Error = err.Error()
	}
	f.result = probeResult{record: record, err: err}
	select {
	case out <- f:
	case <-ctx.Done():
	}
}
