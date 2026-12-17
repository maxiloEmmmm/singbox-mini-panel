package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
)

// subscriptionUpdate 只描述一次更新，面板只读出口结果。示例：指定线路故障 -> current。
type subscriptionUpdate struct {
	// Outbound 是实际下载通道，不包含代理 URL 或凭据。
	Outbound string `json:"outbound"`
	// Fallback 表示已从指定出口回退。
	Fallback bool `json:"fallback"`
	// nodes 仅用于缓存提交和内核渲染。
	nodes []ProxyBackend
	// changed 表示成功提交后需要重新应用数据面。
	changed bool
}

// downloadSubscription 按请求选择出口，仅指定出口失败时再尝试一次 current。
// 示例：main 指定 group-home，不改全局 selector，也不影响其他订阅的连接池。
func (a *App) downloadSubscription(ctx context.Context, cfg Config, sub Subscription, useProxy bool) (subscriptionUpdate, error) {
	route := "direct"
	if useProxy {
		route = sub.UpdateOutbound
		if route == "" {
			route = defaultCurrentSelector
			if strings.TrimSpace(cfg.Update.Proxy) != "" {
				route = "update.proxy"
			}
		}
	}
	nodes, err := a.downloadVia(ctx, cfg, sub, route)
	result := subscriptionUpdate{Outbound: route, nodes: nodes}
	if err == nil || !useProxy || sub.UpdateOutbound == "" || route == defaultCurrentSelector || ctx.Err() != nil {
		return result, err
	}
	a.Logger.Warn("订阅更新回退 name=%s outbound=%s fallback=current err=%v", sub.Key, route, err)
	result.Outbound = defaultCurrentSelector
	result.Fallback = true
	result.nodes, err = a.downloadVia(ctx, cfg, sub, defaultCurrentSelector)
	if err != nil {
		return result, fmt.Errorf("指定出口 %s 不可用，回退 current 失败: %w", route, err)
	}
	return result, nil
}

// downloadVia 为单次尝试创建独立客户端。示例：订阅重定向仍复用同一个出口身份。
func (a *App) downloadVia(ctx context.Context, cfg Config, sub Subscription, route string) ([]ProxyBackend, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	var proxy *url.URL
	var err error
	switch route {
	case "direct":
		// 显式直连不能读取 HTTP_PROXY 等环境变量。
	case "update.proxy":
		proxy, err = url.Parse(strings.TrimSpace(cfg.Update.Proxy))
		if err != nil || proxy.Scheme == "" || proxy.Host == "" {
			return nil, errors.New("update.proxy 必须包含协议和主机")
		}
	default:
		proxy, err = a.subscriptionGatewayURL(route)
		if err != nil {
			return nil, err
		}
	}
	client := newUpdateHTTPClient(defaultTimeout, cfg.Update.DNS, http.ProxyURL(proxy), proxy == nil && cfg.Inbound.Mode != "mixed")
	defer client.CloseIdleConnections()
	a.Logger.Info("开始更新订阅 name=%s outbound=%s", sub.Key, route)
	nodes, skipped, failed, err := fetchSubscription(ctx, client, sub)
	if err != nil {
		// net/http 默认把完整订阅地址（含 token）放入错误。
		var requestErr *url.Error
		if errors.As(err, &requestErr) {
			err = requestErr.Err
		}
		return nil, err
	}
	if len(nodes) == 0 {
		return nil, errors.New("订阅没有可用节点")
	}
	a.Logger.Info("订阅解析完成 name=%s nodes=%d skipped=%d failed=%d outbound=%s", sub.Key, len(nodes), skipped, failed, route)
	return nodes, nil
}
