package main

import (
	"crypto/rand"
	"encoding/json"
	"errors"
	"net"
	"net/url"
	"os"
	"strconv"
)

const subscriptionInbound = "subscription-in"

// subscriptionGateway 只读取内核配置中专用入口的字段。示例：渲染期间复用在用入口。
type subscriptionGateway struct {
	// Type 必须是 HTTP 代理。
	Type string `json:"type"`
	// Tag 用于排除普通业务入口。
	Tag string `json:"tag"`
	// Listen 必须是 IPv4 回环地址。
	Listen string `json:"listen"`
	// Port 是专用入口端口。
	Port int `json:"listen_port"`
	// Users 包含可用出口的认证信息。
	Users []MixedUser `json:"users"`
}

// readSubscriptionGateway 让 CLI 和面板共用内核运行配置。示例：旧配置没有私有入口 -> 返回错误。
func (a *App) readSubscriptionGateway() (subscriptionGateway, error) {
	var config struct {
		// Inbounds 用于定位唯一的订阅入口。
		Inbounds []subscriptionGateway `json:"inbounds"`
	}
	file, err := os.Open(a.SingBoxConfig)
	if err != nil {
		return subscriptionGateway{}, err
	}
	defer file.Close()
	if err = json.NewDecoder(file).Decode(&config); err != nil {
		return subscriptionGateway{}, err
	}
	for _, in := range config.Inbounds {
		if in.Tag == subscriptionInbound && in.Type == "http" && in.Listen == "127.0.0.1" && in.Port > 0 && in.Port <= 65535 {
			return in, nil
		}
	}
	return subscriptionGateway{}, errors.New("运行配置缺少订阅入口")
}

// addSubscriptionGateway 仅在运行配置中创建认证入口。示例：两条相同 URL 的订阅分别以 group-home 和 static-jp 登录。
func (a *App) addSubscriptionGateway(doc map[string]any, backends []ProxyBackend) error {
	passwords := make(map[string]string, len(backends)+1)
	port := 0
	// 单独 render 不会重启内核，仍在使用的端口和身份必须保持有效。
	if previous, err := a.readSubscriptionGateway(); err == nil && clashAPIReady() {
		port = previous.Port
		for _, user := range previous.Users {
			passwords[user.Username] = user.Password
		}
	} else {
		listener, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			return err
		}
		defer listener.Close()
		port = listener.Addr().(*net.TCPAddr).Port
	}
	users := make([]map[string]string, 0, len(backends)+1)
	rules := make([]map[string]any, 0, len(backends)+1)
	// 只对私有入口按身份选路。示例：普通 mixed 的同名用户不命中此规则。
	add := func(tag string) {
		password := passwords[tag]
		if password == "" {
			password = rand.Text()
		}
		users = append(users, map[string]string{"username": tag, "password": password})
		rules = append(rules, map[string]any{"inbound": subscriptionInbound, "auth_user": tag, "action": "route", "outbound": tag})
	}
	add(defaultCurrentSelector)
	for _, backend := range backends {
		add(backend.BackendTag())
	}
	doc["inbounds"] = append(doc["inbounds"].([]map[string]any), map[string]any{
		"type": "http", "tag": subscriptionInbound, "listen": "127.0.0.1", "listen_port": port, "users": users,
	})
	route := doc["route"].(map[string]any)
	route["rules"] = append(rules, route["rules"].([]map[string]any)...)
	return nil
}

// subscriptionGatewayURL 只向已验证的回环入口发送认证信息。示例：已删除节点 -> 由调用方回退 current。
func (a *App) subscriptionGatewayURL(tag string) (*url.URL, error) {
	in, err := a.readSubscriptionGateway()
	if err != nil {
		return nil, err
	}
	for _, user := range in.Users {
		if user.Username == tag && user.Password != "" {
			return &url.URL{Scheme: "http", Host: net.JoinHostPort(in.Listen, strconv.Itoa(in.Port)), User: url.UserPassword(tag, user.Password)}, nil
		}
	}
	return nil, errors.New("运行中的订阅入口没有该出口")
}
