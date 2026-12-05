module("luci.controller.nginx_proxy", package.seeall)

local http  = require "luci.http"
local disp  = require "luci.dispatcher"
local sys   = require "luci.sys"
local tmpl  = require "luci.template"
local fs    = require "nixio.fs"
local nixio = require "nixio"
local uci   = require "luci.model.uci".cursor()
local translate = require "luci.i18n".translate

local DATA_DIR = "/etc/nginx-proxy"

-- Fail2ban 防护的全局阈值；未保存过时用默认值。
local function load_settings()
	local s = uci:get_all("nginx_proxy", "settings") or {}
	local function num(v, def, min, max)
		v = tonumber(v)
		if not v then return def end
		v = math.floor(v)
		if v < min then return min end
		if v > max then return max end
		return v
	end
	local codes = {}
	for c in tostring(s.f2b_codes or ""):gmatch("%d+") do
		if c == "401" or c == "403" then codes[#codes + 1] = c end
	end
	if #codes == 0 then codes = { "401", "403" } end
	local code = table.concat(codes, " ")
	return {
		maxretry = num(s.f2b_maxretry, 5, 1, 100),
		findtime = num(s.f2b_findtime, 600, 60, 86400),
		bantime  = num(s.f2b_bantime, 3600, 60, 604800),
		codes    = code,
		code401  = code:find("401", 1, true) ~= nil,
		code403  = code:find("403", 1, true) ~= nil,
	}
end

local function guard_status()
	local st = {
		running = false, table = false, banned4 = 0, banned6 = 0, banned = 0,
		maxretry = 5, findtime = 600, bantime = 3600, codes = "401 403",
	}
	local out = sys.exec("/usr/sbin/nginx-proxy-guard status 2>/dev/null") or ""
	for line in out:gmatch("[^\n]+") do
		local k, v = line:match("^([%w_]+)=(.*)$")
		if k then st[k] = v end
	end
	st.running = st.running == "yes"
	st.table = st.table == "yes"
	st.banned4 = tonumber(st.banned4) or 0
	st.banned6 = tonumber(st.banned6) or 0
	st.banned = st.banned4 + st.banned6
	st.maxretry = tonumber(st.maxretry) or 5
	st.findtime = tonumber(st.findtime) or 600
	st.bantime = tonumber(st.bantime) or 3600
	return st
end


-- WAN 丢弃日志限速是 fw4 的系统级设置；状态由 helper 的 wanlog status 提供。
local function wanlog_status()
	local st = {
		enabled = false, zone = "", current_log = "", current_limit = "", limit = "10/minute",
		original_log_set = false, original_log = "",
		original_limit_set = false, original_limit = "",
		drift = false,
	}
	local out = sys.exec("/usr/sbin/nginx-proxy wanlog status 2>/dev/null") or ""
	for line in out:gmatch("[^\n]+") do
		local k, v = line:match("^([%w_]+)=(.*)$")
		if k then st[k] = v end
	end
	st.enabled = st.enabled == "yes"
	st.original_log_set = st.original_log_set == "1"
	st.original_limit_set = st.original_limit_set == "1"
	st.drift = st.enabled and (st.current_log ~= "1" or st.current_limit ~= st.limit)
	return st
end

function index()
	entry({"admin", "services", "nginx_proxy"}, call("action_page"), translate("Nginx Reverse Proxy"), 62).leaf = true
end

local function slug(s)
	s = (s or ""):lower():gsub("[^a-z0-9_%-]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
	if s == "" then s = "site" end
	return s
end

-- 已安装的包版本：读 apk / opkg 的数据库，取不到就显示 unknown
local function pkgver(pkg)
	local function scan(path, namekey, verkey)
		local f = io.open(path, "r")
		if not f then return nil end
		local name, ver
		for line in f:lines() do
			if line == "" then
				if name == pkg and ver then f:close(); return ver end
				name, ver = nil, nil
			else
				local k, v = line:match("^([%w%-]+):%s*(.+)$")
				if k == namekey then name = v
				elseif k == verkey then ver = v end
			end
		end
		f:close()
		if name == pkg and ver then return ver end
		return nil
	end
	return scan("/lib/apk/db/installed", "P", "V")
		or scan("/usr/lib/opkg/status", "Package", "Version")
		or "unknown"
end

local function apply_config()
	return sys.exec("/usr/sbin/nginx-proxy apply 2>&1") or ""
end

local function cert_options()
	local list = {}
	for f in fs.glob("/etc/ssl/acme/*.crt") do
		local key = f:gsub("%.crt$", ".key")
		if fs.access(key) then
			list[#list + 1] = { path = f, key = key, label = fs.basename(f):gsub("%.crt$", "") }
		end
	end
	for f in fs.glob(DATA_DIR .. "/certs/*.crt") do
		local key = f:gsub("%.crt$", ".key")
		if fs.access(key) then
			list[#list + 1] = { path = f, key = key, label = "uploaded: " .. fs.basename(f):gsub("%.crt$", "") }
		end
	end
	return list
end

local function cert_allowed(path)
	if path == "" then return true end
	for _, c in ipairs(cert_options()) do
		if c.path == path then return true end
	end
	return false
end

local function load_rules()
	local rules = {}
	uci:foreach("nginx_proxy", "proxy", function(s)
		rules[#rules + 1] = {
			id      = s[".name"],
			name    = s.name or s[".name"],
			domain  = s.domain or "",
			listen  = s.listen or "443",
			target  = s.target or "",
			ws      = s.websocket == "1",
			enabled = s.enabled ~= "0",
			auth    = s.auth == "1",
			cert    = s.cert or "",
			family  = s.ip_family or "both",
			extra   = (s.extra or "") ~= "",
			allow   = s.allow_wan == "1",
			redirect = s.redirect == "1",
			f2b     = s.f2b == "1",
		}
	end)
	table.sort(rules, function(a, b) return a.name < b.name end)
	return rules
end

local function load_users()
	local users = {}
	uci:foreach("nginx_proxy", "user", function(s)
		if s.username and s.username ~= "" then
			users[#users + 1] = { id = s[".name"], username = s.username }
		end
	end)
	table.sort(users, function(a, b) return a.username < b.username end)
	return users
end

-- 先提交 uci 再 apply：反过来的话 apply 渲染的还是旧配置（会慢一拍）
local function apply_and_return()
	uci:commit("nginx_proxy")
	return { out = apply_config(), err = "" }
end

local function handle_post()
	local action = http.formvalue("action")
	if not action then return nil end
	if http.formvalue("token") ~= disp.context.authtoken then
		return { out = "", err = translate("Invalid token, please reload the page.") }
	end

	if action == "delete" then
		local id = http.formvalue("id")
		if id then uci:delete("nginx_proxy", id); fs.remove(DATA_DIR .. "/htpasswd/" .. id) end
		return apply_and_return()
	end

	if action == "adduser" then
		local uname = (http.formvalue("username") or ""):gsub("%s", "")
		local pw = http.formvalue("password") or ""
		if not uname:match("^[%w%._%-]+$") or pw == "" then
			return { out = "", err = translate("User name (letters, digits, . _ -) and password are required.") }
		end
		local tmp = "/tmp/.np-pw-" .. tostring(os.time()) .. "-" .. tostring(math.random(10000))
		local f = nixio.open(tmp, "w", "600")
		if not f then return { out = "", err = translate("Cannot write temp file.") } end
		f:write(pw .. "\n"); f:close()
		local hash = (sys.exec("openssl passwd -apr1 -in " .. tmp .. " 2>/dev/null") or ""):gsub("%s+$", "")
		fs.remove(tmp)
		if not hash:match("%$apr1%$") then
			return { out = "", err = translate("Could not hash the password.") }
		end
		local existing = nil
		uci:foreach("nginx_proxy", "user", function(s)
			if s.username == uname then existing = s[".name"] end
		end)
		local sec = existing or ("user_" .. uname)
		uci:section("nginx_proxy", "user", sec)
		uci:set("nginx_proxy", sec, "username", uname)
		uci:set("nginx_proxy", sec, "hash", hash)
		local r = apply_and_return()
		r.out = translate("User saved: ") .. uname .. "\n" .. (r.out or "")
		return r
	end

	if action == "deluser" then
		local id = http.formvalue("id")
		if id and uci:get("nginx_proxy", id) then uci:delete("nginx_proxy", id) end
		return apply_and_return()
	end

	if action == "toggle" then
		local id = http.formvalue("id")
		if id and uci:get("nginx_proxy", id) then
			uci:set("nginx_proxy", id, "enabled", http.formvalue("value") == "1" and "1" or "0")
		end
		return apply_and_return()
	end

	if action == "saveguard" then
		local maxretry = tonumber(http.formvalue("f2b_maxretry"))
		local findtime = tonumber(http.formvalue("f2b_findtime"))
		local bantime  = tonumber(http.formvalue("f2b_bantime"))
		if not maxretry or maxretry < 1 or maxretry > 100
			or not findtime or findtime < 60 or findtime > 86400
			or not bantime or bantime < 60 or bantime > 604800 then
			return { out = "", err = translate("Thresholds are out of range.") }
		end
		local codes = {}
		if http.formvalue("f2b_code_401") == "1" then codes[#codes + 1] = "401" end
		if http.formvalue("f2b_code_403") == "1" then codes[#codes + 1] = "403" end
		if #codes == 0 then
			return { out = "", err = translate("Select at least one HTTP status.") }
		end
		uci:section("nginx_proxy", "settings", "settings")
		uci:set("nginx_proxy", "settings", "f2b_maxretry", tostring(math.floor(maxretry)))
		uci:set("nginx_proxy", "settings", "f2b_findtime", tostring(math.floor(findtime)))
		uci:set("nginx_proxy", "settings", "f2b_bantime", tostring(math.floor(bantime)))
		uci:set("nginx_proxy", "settings", "f2b_codes", table.concat(codes, " "))
		return apply_and_return()
	end

	if action == "unban" then
		local ip = (http.formvalue("ip") or ""):gsub("%s", "")
		if not ip:match("^[%w:%.]+$") or #ip > 45 then
			return { out = "", err = translate("Invalid IP address.") }
		end
		return { out = sys.exec("/usr/sbin/nginx-proxy-guard unban " .. ip .. " 2>&1"), err = "" }
	end

	if action == "flushguard" then
		return { out = sys.exec("/usr/sbin/nginx-proxy-guard flush 2>&1"), err = "" }
	end

	if action == "wanlog_on" then
		return { out = sys.exec("/usr/sbin/nginx-proxy wanlog on 2>&1"), err = "" }
	end

	if action == "wanlog_off" then
		return { out = sys.exec("/usr/sbin/nginx-proxy wanlog off 2>&1"), err = "" }
	end

	if action == "upload" then
		local cname = (http.formvalue("cert_name") or ""):gsub("[^A-Za-z0-9_.%-]", "")
		local crt = http.formvalue("cert_pem") or ""
		local key = http.formvalue("key_pem") or ""
		if cname == "" or crt == "" or key == "" then
			return { out = "", err = translate("Name, certificate and private key are all required.") }
		end
		if not crt:match("BEGIN CERTIFICATE") or not key:match("PRIVATE KEY") then
			return { out = "", err = translate("That does not look like PEM certificate/key.") }
		end
		fs.mkdirr(DATA_DIR .. "/certs")
		local cf = DATA_DIR .. "/certs/" .. cname .. ".crt"
		local kf = DATA_DIR .. "/certs/" .. cname .. ".key"
		local a = nixio.open(cf, "w", "600"); a:write(crt); a:close()
		local b = nixio.open(kf, "w", "600"); b:write(key); b:close()
		local chk = sys.exec("openssl x509 -in " .. cf .. " -noout -subject 2>&1")
		if not chk:match("subject") then
			fs.remove(cf); fs.remove(kf)
			return { out = "", err = translate("Certificate did not parse: ") .. chk }
		end
		return { out = translate("Certificate uploaded: ") .. cname, err = "" }
	end

	if action == "save" then
		local id = http.formvalue("id")
		local name = (http.formvalue("name") or ""):gsub("^%s+", ""):gsub("%s+$", "")
		local target = (http.formvalue("target") or ""):gsub("%s", "")
		local listen = (http.formvalue("listen") or "443"):gsub("%s", "")
		local domain = (http.formvalue("domain") or ""):gsub("%s", "")
		local tgt = target:gsub("^https://", ""):gsub("^http://", "")
		if name == "" or tgt == "" or not tgt:match("^[%w%._%[%]:%-]+:%d+$") then
			return { out = "", err = translate("Name and target (host:port, http(s):// optional) are required.") }
		end
		if not listen:match("^%d+$") or tonumber(listen) < 1 or tonumber(listen) > 65535 then
			return { out = "", err = translate("Listen port must be a number.") }
		end
		if domain ~= "" and not domain:match("^[%w%.%*_%-]+$") then
			return { out = "", err = translate("Invalid domain name.") }
		end
		local family = http.formvalue("ip_family") or "both"
		if family ~= "both" and family ~= "ipv4" and family ~= "ipv6" then
			return { out = "", err = translate("Invalid IP family.") }
		end
		local extra = (http.formvalue("extra") or ""):gsub("\r\n", "\n")
		for rawline in extra:gmatch("[^\n]+") do
			local line = rawline:gsub("^%s+", ""):gsub("%s+$", "")
			if line ~= "" then
				if line:find("[{}]") or not line:match(";$") then
					return { out = "", err = translate("Extra directives must be one per line and end with ';' (no braces).") }
				end
			end
		end
		local cert = http.formvalue("cert") or ""
		if not cert_allowed(cert) then
			return { out = "", err = translate("Unknown certificate.") }
		end
		local sec = (id ~= "") and id or ("proxy_" .. slug(name))
		uci:section("nginx_proxy", "proxy", sec)
		uci:set("nginx_proxy", sec, "name", name)
		uci:set("nginx_proxy", sec, "target", target)
		uci:set("nginx_proxy", sec, "listen", listen)
		uci:set("nginx_proxy", sec, "domain", domain)
		uci:delete("nginx_proxy", sec, "path")
		uci:set("nginx_proxy", sec, "enabled", http.formvalue("enabled") == "1" and "1" or "0")
		uci:set("nginx_proxy", sec, "websocket", http.formvalue("websocket") == "1" and "1" or "0")
		uci:set("nginx_proxy", sec, "allow_wan", http.formvalue("allow_wan") == "1" and "1" or "0")
		uci:set("nginx_proxy", sec, "ip_family", family)
		uci:set("nginx_proxy", sec, "redirect", http.formvalue("redirect") == "1" and "1" or "0")
		uci:set("nginx_proxy", sec, "f2b", http.formvalue("f2b") == "1" and "1" or "0")
		if extra ~= "" then
			uci:set("nginx_proxy", sec, "extra", extra)
		else
			uci:delete("nginx_proxy", sec, "extra")
		end

		if cert ~= "" then
			uci:set("nginx_proxy", sec, "cert", cert)
			uci:set("nginx_proxy", sec, "key", cert:gsub("%.crt$", ".key"))
		else
			uci:delete("nginx_proxy", sec, "cert")
			uci:delete("nginx_proxy", sec, "key")
		end

		uci:set("nginx_proxy", sec, "auth", http.formvalue("auth") == "1" and "1" or "0")
		-- 清掉旧版每规则密码文件与字段
		fs.remove(DATA_DIR .. "/htpasswd/" .. sec)
		uci:delete("nginx_proxy", sec, "auth_user")

		return apply_and_return()
	end
end

function action_page()
	local result = nil
	if http.getenv("REQUEST_METHOD") == "POST" then
		result = handle_post()
	end
	local edit = nil
	local eid = http.formvalue("edit")
	if eid then
		local all = uci:get_all("nginx_proxy", eid)
		if all then
			edit = {
				id = eid, name = all.name or eid, domain = all.domain or "",
				listen = all.listen or "443", target = all.target or "",
				ws = all.websocket == "1", enabled = all.enabled ~= "0",
				auth = all.auth == "1", cert = all.cert or "",
				family = all.ip_family or "both", extra = all.extra or "",
				allow = all.allow_wan == "1",
				redirect = all.redirect == "1",
				f2b = all.f2b == "1",
			}
		end
	end
	local conftext = nil
	local cid = http.formvalue("conf")
	if cid and cid:match("^[%w_%-]+$") and uci:get("nginx_proxy", cid) then
		conftext = sys.exec("/usr/sbin/nginx-proxy show " .. cid .. " 2>&1")
	end
	tmpl.render("nginx_proxy/main", {
		rules = load_rules(),
		users = load_users(),
		certs = cert_options(),
		token = disp.context.authtoken,
		result = result,
		edit = edit,
		settings = load_settings(),
		guard = guard_status(),
		wanlog = wanlog_status(),
		conftext = conftext,
		confid = cid,
		appver = pkgver("luci-app-nginx-proxy"),
	})
end
