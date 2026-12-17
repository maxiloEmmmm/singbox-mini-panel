package main

// snapshot 只复制面板需要的运行状态，供连接轮询复用。示例：两个组 -> 各自的最新出口和采样。
func (r *GroupRuntime) snapshot() map[string]DynamicGroupStatus {
	if r == nil {
		return nil
	}
	r.Mutex.Lock()
	defer r.Mutex.Unlock()
	out := make(map[string]DynamicGroupStatus, len(r.Groups))
	for key, group := range r.Groups {
		out[key] = cloneDynamicGroupStatus(*group)
	}
	return out
}

// observe 更新选择器实际值，不改变择优依据。示例：内核恢复了 B -> 当前出口显示 B。
func (r *GroupRuntime) observe(key, member, tag string) {
	r.Mutex.Lock()
	defer r.Mutex.Unlock()
	item := r.ensureLocked(key)
	item.CurrentMember = member
	item.CurrentTag = tag
}
