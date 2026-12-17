package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"time"
)

// errProbePath 表示该路径本次不可达，不能只凭这个错误给节点定责。
var errProbePath = errors.New("出口探测未通过")

// delayFailure 识别原版与带阶段字段的 Clash 测速错误。
type delayFailure struct {
	// Message 仅用来识别原版错误，不写入日志。
	Message string `json:"message"`
	// Stage 区分解析、网络、拨号和请求失败。
	Stage string `json:"stage"`
}

// delayClient 复用 Clash 连接，允许控制接口在节点超时后返回失败阶段。
var delayClient = &http.Client{Timeout: time.Duration(defaultProbeTimeoutMS+500) * time.Millisecond}

// delayEndpoint 构造测量地址。示例：static-a -> /proxies/static-a/delay。
func delayEndpoint(tag, target string) string {
	endpoint := url.URL{Scheme: "http", Host: defaultClashAPIListen, Path: "/proxies/" + url.PathEscape(tag) + "/delay"}
	query := endpoint.Query()
	query.Set("timeout", strconv.Itoa(defaultProbeTimeoutMS))
	query.Set("url", target)
	endpoint.RawQuery = query.Encode()
	return endpoint.String()
}

// fetchClashDelay 保留原有接口供独立测速调用。示例：Clash 返回 delay=30 -> 30ms。
func fetchClashDelay(client *http.Client, endpoint string) (int, error) {
	return requestClashDelay(context.Background(), client, endpoint)
}

// requestClashDelay 对同一目标只做一次测量。示例：旧版 Timeout -> 路径未通。
func requestClashDelay(ctx context.Context, client *http.Client, endpoint string) (int, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return 0, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	decoder := json.NewDecoder(io.LimitReader(resp.Body, 1024))
	if resp.StatusCode != http.StatusOK {
		var failure delayFailure
		if err := decoder.Decode(&failure); err != nil {
			return 0, fmt.Errorf("Clash API %d: %w", resp.StatusCode, err)
		}
		// 允许旧版协议。控制面 502、非标准响应和取消不作为切换依据。
		known := resp.StatusCode == http.StatusGatewayTimeout && failure.Message == "Timeout" ||
			resp.StatusCode == http.StatusServiceUnavailable && failure.Message == "An error occurred in the delay test"
		if known && (failure.Stage == "" || failure.Stage == "outbound" || failure.Stage == "request" || failure.Stage == "dns" || failure.Stage == "network") {
			return 0, fmt.Errorf("%w (HTTP %d, stage=%s)", errProbePath, resp.StatusCode, firstNonEmpty(failure.Stage, "legacy"))
		}
		return 0, fmt.Errorf("Clash API %d", resp.StatusCode)
	}
	var data clashDelayResponse
	if err := decoder.Decode(&data); err != nil {
		return 0, err
	}
	if data.Delay <= 0 {
		return 0, errors.New("探测超时")
	}
	return data.Delay, nil
}
