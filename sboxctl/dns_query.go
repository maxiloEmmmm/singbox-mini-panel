package main

import (
	"context"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"strconv"
	"strings"

	"golang.org/x/net/dns/dnsmessage"
	"golang.org/x/net/proxy"
)

// dnsCheckDest 仅标识内核劫持的内部查询，不新增监听端口。通过入站日志关联本次查询。
const dnsCheckDest = "172.19.0.2:53053"

// dnsCheckConn 经已有入站访问内核，避免宿主 hosts、解析器缓存和自动重试。
// 示例：TUN -> 直接查虚拟网关，mixed-only -> 经本机 SOCKS 提交 TCP DNS。
func dnsCheckConn(ctx context.Context, inbound InboundConfig) (net.Conn, error) {
	var dial net.Dialer
	if inbound.Mode != "mixed" {
		return dial.DialContext(ctx, "tcp4", dnsCheckDest)
	}
	addr := inbound.Mixed.Listen
	if addr == "" || addr == "0.0.0.0" {
		addr = "127.0.0.1"
	} else if addr == "::" {
		addr = "::1"
	}
	var auth *proxy.Auth
	if len(inbound.Mixed.Users) > 0 {
		user := inbound.Mixed.Users[0]
		auth = &proxy.Auth{User: user.Username, Password: user.Password}
	}
	socks, err := proxy.SOCKS5("tcp", net.JoinHostPort(addr, strconv.Itoa(inbound.Mixed.Port)), auth, &dial)
	if err != nil {
		return nil, err
	}
	d, ok := socks.(proxy.ContextDialer)
	if !ok {
		return nil, errors.New("SOCKS 不支持取消")
	}
	return d.DialContext(ctx, "tcp", dnsCheckDest)
}

// queryCheckDomain 用一条带期限的 TCP 连接发送一条查询。
// 示例：收到 FakeIP、SERVFAIL 或无 A 记录 -> 未通过，仍需节点实测。
func queryCheckDomain(ctx context.Context, inbound InboundConfig) error {
	conn, err := dnsCheckConn(ctx, inbound)
	if err != nil {
		return err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	if until, ok := ctx.Deadline(); ok {
		if err = conn.SetDeadline(until); err != nil {
			return err
		}
	}
	name, err := dnsmessage.NewName(dnsCheckDomain + ".")
	if err != nil {
		return err
	}
	var id [2]byte
	if _, err = rand.Read(id[:]); err != nil {
		return err
	}
	question := dnsmessage.Question{Name: name, Type: dnsmessage.TypeA, Class: dnsmessage.ClassINET}
	query := dnsmessage.Message{Header: dnsmessage.Header{ID: binary.BigEndian.Uint16(id[:]), RecursionDesired: true}, Questions: []dnsmessage.Question{question}}
	packet, err := query.AppendPack(make([]byte, 2, 128))
	if err != nil {
		return err
	}
	binary.BigEndian.PutUint16(packet, uint16(len(packet)-2))
	if _, err = conn.Write(packet); err != nil {
		return err
	}
	var size [2]byte
	if _, err = io.ReadFull(conn, size[:]); err != nil {
		return err
	}
	data := make([]byte, binary.BigEndian.Uint16(size[:]))
	if _, err = io.ReadFull(conn, data); err != nil {
		return err
	}
	var answer dnsmessage.Message
	if err = answer.Unpack(data); err != nil {
		return err
	}
	if answer.ID != query.ID || !answer.Response || answer.Truncated || answer.RCode != dnsmessage.RCodeSuccess ||
		len(answer.Questions) != 1 || answer.Questions[0].Type != question.Type ||
		answer.Questions[0].Class != question.Class ||
		!strings.EqualFold(answer.Questions[0].Name.String(), question.Name.String()) {
		return errors.New("DNS 无有效应答")
	}
	fake := netip.MustParsePrefix(defaultFakeIPRange)
	for _, rr := range answer.Answers {
		if a, ok := rr.Body.(*dnsmessage.AResource); ok {
			ip := netip.AddrFrom4(a.A)
			if ip.IsGlobalUnicast() && !ip.IsPrivate() && !fake.Contains(ip) {
				return nil
			}
		}
	}
	return errors.New("DNS 未返回真实地址")
}
