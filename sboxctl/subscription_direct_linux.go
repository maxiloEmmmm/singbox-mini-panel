package main

import "syscall"

// tunOutputMark 与本机 TUN 的 auto_redirect_output_mark 共用，避免 DNS 和下载被再次接管。
const tunOutputMark = 0x2024

// markSubscriptionSocket 在 connect 前标记直连套接字。示例：订阅域名重定向 -> 新连接仍跳过 TUN。
func markSubscriptionSocket(_, _ string, conn syscall.RawConn) error {
	var markErr error
	err := conn.Control(func(fd uintptr) {
		markErr = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_MARK, tunOutputMark)
	})
	if err != nil {
		return err
	}
	// 标记失败时向上返回错误，不能把一次直连悄悄交给代理。
	return markErr
}
