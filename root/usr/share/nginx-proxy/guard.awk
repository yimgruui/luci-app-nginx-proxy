# nginx-proxy-guard 的解析器：读取 npxy_guard 日志格式
#   $remote_addr $msec $status $request_method $request_uri
# 只统计 401/403，达到阈值后把来源 IP 放进 nftables 集合，由集合 timeout 自动解封。

function valid_ip(ip,   a, i) {
	if (ip ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
		split(ip, a, ".")
		for (i = 1; i <= 4; i++)
			if (a[i] + 0 > 255)
				return 0
		return 1
	}
	if (ip ~ /^[0-9A-Fa-f:]+$/ && index(ip, ":") > 0)
		return 1
	return 0
}

function lan_route(ip,   cmd) {
	cmd = "ip route get " ip " 2>/dev/null | grep -Eq 'dev " lan_if "| local '"
	return system(cmd) == 0
}

function static_path(uri) {
	if (uri ~ /^\/(luci-static|static)\//)
		return 1
	if (uri ~ /^\/(favicon\.ico|manifest\.json)(\?|$)/)
		return 1
	if (uri ~ /\.(js|css|png|jpe?g|gif|svg|ico|woff2?|ttf|map)(\?|$)/)
		return 1
	return 0
}

function private_ip(ip) {
	if (ip ~ /^127\./ || ip ~ /^10\./ || ip ~ /^192\.168\./ || ip ~ /^169\.254\./)
		return 1
	if (ip ~ /^172\.(1[6-9]|2[0-9]|3[01])\./)
		return 1
	if (ip ~ /^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\./)
		return 1
	if (ip == "::1")
		return 1
	if (tolower(ip) ~ /^f[cd]/ || tolower(ip) ~ /^fe[89ab]/)
		return 1
	return 0
}

{
	ip = $1
	ts = $2 + 0
	st = $3 + 0

	if (!valid_ip(ip) || private_ip(ip) || ts <= 0)
		next
	if (static_path($5))
		next
	if (index(" " codes " ", " " st " ") == 0)
		next

	if (fails[ip] > 0 && ts - first[ip] > findtime)
		fails[ip] = 0
	if (fails[ip] == 0)
		first[ip] = ts
	fails[ip]++

	if (fails[ip] < maxretry)
		next

	# 路由器自身/LAN 客户端（GUA 也可能来自 LAN）不封禁
	if (lan_route(ip)) {
		fails[ip] = 0
		next
	}

	setname = (index(ip, ":") ? "banned6" : "banned4")
	cmd = "nft delete element inet " table " " setname " { " ip " } 2>/dev/null; " \
	      "nft add element inet " table " " setname " { " ip " timeout " bantime "s } 2>/dev/null; " \
	      "logger -t nginx-proxy-guard 'banned " ip " for " bantime "s'"
	system(cmd)
	fails[ip] = 0
}
