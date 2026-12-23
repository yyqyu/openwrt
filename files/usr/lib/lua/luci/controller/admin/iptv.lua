module("luci.controller.admin.iptv", package.seeall)

-- IPTV 管理：状态总览 / 配置在线编辑 / 触发更新 / 查看日志
-- 数据目录由固件内置（files/opt/iptv/），运行时路径与 main.py 写死的相对路径一致。

local CONFIG_DIR = "/opt/iptv/htpc/iptv/live/config"
local WWW_DIR    = "/www/iptv"
local RUN_SCRIPT = "/opt/iptv/run-iptv.sh"
local LOG_FILE   = "/opt/iptv/iptv-run.log"

-- 可在线编辑的配置文件白名单（key 用于 URL 传参，file 为真实文件名）
-- 不含 run_counter.txt：那是程序自动维护的运行计数，手改无意义。
local EDITABLE = {
	{ key = "subscribe",            file = "subscribe.txt",            desc = "订阅源列表，每行一个地址" },
	{ key = "demo",                 file = "demo.txt",                 desc = "频道分类与别名。分类行以 ,#genre# 结尾；频道行的别名用 | 分隔，例如 CCTV1|CCTV-1|CCTV综合" },
	{ key = "templates",            file = "templates.txt",            desc = "正则匹配模板" },
	{ key = "local",                file = "local.txt",                desc = "本地自定义源，每行一个地址" },
	{ key = "blacklist",            file = "blacklist.txt",            desc = "黑名单。程序每次运行前逐条复检，恢复的自动移出，仍不通的保留" },
	{ key = "resolution_blacklist", file = "resolution_blacklist.txt", desc = "分辨率黑名单" },
}

-- ---------------------------------------------------------------- 基础工具

local function readfile(path)
	local f = io.open(path, "r")
	if not f then return nil end
	local s = f:read("*a"); f:close()
	return s
end

local function writefile(path, content)
	local f = io.open(path, "w")
	if not f then return false end
	f:write(content); f:close()
	return true
end

local function filesize(path)
	local f = io.open(path, "r")
	if not f then return 0 end
	local sz = f:seek("end") or 0
	f:close()
	return sz
end

local function countlines(path)
	local n = 0
	local f = io.open(path, "r")
	if not f then return 0 end
	for _ in f:lines() do n = n + 1 end
	f:close()
	return n
end

local function count_channels(path)
	-- m3u 里 #EXTINF 行数 = 频道数
	local n = 0
	local f = io.open(path, "r")
	if not f then return 0 end
	for line in f:lines() do
		if line:sub(1, 8) == "#EXTINF" then n = n + 1 end
	end
	f:close()
	return n
end

local function exec(cmd)
	local ok, out = pcall(luci.util.exec, cmd)
	if not ok or not out then return "" end
	return out
end

local function find_editable(key)
	if not key then return nil end
	for _, e in ipairs(EDITABLE) do
		if e.key == key then return e end
	end
	return nil
end

-- ---------------------------------------------------------------- 状态采集

local function last_run()
	local s = readfile(CONFIG_DIR .. "/run_counter.txt")
	if not s then return "" end
	return s:match('last_run"%s*:%s*"([^"]*)"') or ""
end

local function lan_ip()
	local ip = exec("uci -q get network.lan.ipaddr"):gsub("%s+$", "")
	if ip == "" then
		ip = exec("uci -q get network.wan.ipaddr"):gsub("%s+$", "")
	end
	return ip
end

local function cron_active()
	local n = tonumber(exec("grep -c 'run-iptv.sh' /etc/crontabs/root 2>/dev/null")) or 0
	return n > 0
end

local function is_running()
	return exec("pgrep -f '[r]un-iptv.sh' >/dev/null 2>&1 && echo yes"):match("yes") ~= nil
end

local function proxy_bypass()
	-- 检测用的放行规则在不在。25.12 的 PassWall 走 nftables，所以主要看 nft；
	-- iptables 只在老式 PassWall 下才有。
	local n = tonumber(exec("nft list ruleset 2>/dev/null | grep -c 'skuid 61000'")) or 0
	local i = tonumber(exec("iptables -t mangle -S OUTPUT 2>/dev/null | grep -c 'uid-owner 61000'")) or 0
	return (n + i) > 0
end

local function status_data()
	local m3u = WWW_DIR .. "/iptv.m3u"
	return {
		installed  = (filesize(RUN_SCRIPT) > 0),
		running    = is_running(),
		cron       = cron_active(),
		bypass     = proxy_bypass(),
		last_run   = last_run(),
		ip         = lan_ip(),
		log_exists = (filesize(LOG_FILE) > 0),
		m3u_size   = filesize(m3u),
		m3u_count  = count_channels(m3u),
		m3u_time   = exec("stat -c %y " .. m3u .. " 2>/dev/null | cut -d. -f1"):gsub("%s+$", ""),
		results    = {
			{ name = "iptv.m3u",         desc = "主订阅（IPv4）" },
			{ name = "iptv.txt",         desc = "纯地址列表" },
			{ name = "iptv-ipv6.m3u",    desc = "IPv6 订阅" },
			{ name = "stats.txt",        desc = "去重统计" },
			{ name = "e.xml",            desc = "EPG 电子节目单" },
		},
	}
end

-- ---------------------------------------------------------------- 路由

function index()
	-- 父节点必须是 firstchild()/alias() 这类菜单节点，LuCI 才会渲染二级标签；
	-- 用 call() 会把本节点变成"单页"，子项全部不显示。子项还需带标题才会进标签栏。
	entry({"admin", "services", "iptv"}, firstchild(), _("IPTV"), 89).dependent = false
	entry({"admin", "services", "iptv", "status"}, call("action_status"), _("运行状态"), 1).leaf = true
	entry({"admin", "services", "iptv", "config"}, call("action_config"), _("配置编辑"), 2).leaf = true
	entry({"admin", "services", "iptv", "log"}, call("action_log"), _("运行日志"), 3).leaf = true
	entry({"admin", "services", "iptv", "load"}, call("action_load")).leaf = true
	entry({"admin", "services", "iptv", "save"}, call("action_save")).leaf = true
	entry({"admin", "services", "iptv", "run"}, call("action_run")).leaf = true
end

function action_status()
	luci.template.render("iptv/status", {
		st   = status_data(),
		token = (luci.dispatcher.context and luci.dispatcher.context.authtoken) or "",
	})
end

function action_config()
	luci.template.render("iptv/config", {
		files = EDITABLE,
		token = (luci.dispatcher.context and luci.dispatcher.context.authtoken) or "",
	})
end

function action_log()
	luci.template.render("iptv/log", {
		log  = exec("tail -n 200 " .. LOG_FILE .. " 2>/dev/null"),
		token = (luci.dispatcher.context and luci.dispatcher.context.authtoken) or "",
	})
end

-- ---------------------------------------------------------------- 数据接口

function action_load()
	local e = find_editable(luci.http.formvalue("file"))
	if not e then
		luci.http.status(404, "Not Found")
		luci.http.write("unknown file")
		return
	end
	local body = readfile(CONFIG_DIR .. "/" .. e.file)
	luci.http.prepare_content("text/plain; charset=utf-8")
	luci.http.write(body or "")
end

function action_save()
	-- 双重 CSRF 校验：LuCI dispatcher 已强校验，这里再挡一次
	local token = luci.http.formvalue("token")
	local ctx = luci.dispatcher.context
	if not token or not ctx or token ~= ctx.authtoken then
		luci.http.status(403, "Forbidden")
		luci.http.write("forbidden")
		return
	end

	local e = find_editable(luci.http.formvalue("file"))
	if not e then
		luci.http.status(400, "Bad Request")
		luci.http.write("unknown file")
		return
	end

	local content = luci.http.formvalue("content")
	if content == nil then
		luci.http.status(400, "Bad Request")
		luci.http.write("missing content")
		return
	end
	-- 内容长度上限 128KB：uhttpd 对 POST body 有限制，留足余量
	if #content > 128 * 1024 then
		luci.http.status(400, "Bad Request")
		luci.http.write("content too large")
		return
	end

	local path = CONFIG_DIR .. "/" .. e.file
	-- 保存前留一份 .bak，方便手滑回退
	local old = readfile(path)
	if old then writefile(path .. ".bak", old) end

	if not writefile(path, content) then
		luci.http.status(500, "Internal Server Error")
		luci.http.write("write failed")
		return
	end

	-- 恢复属主：运行脚本每次会 chown，但这里保存后立刻保持一致更稳妥
	-- 用数字 UID（61000），不依赖 /etc/passwd 里是否有 iptv 条目
	exec("chown 61000:61000 " .. path .. " 2>/dev/null")

	luci.http.prepare_content("application/json")
	luci.http.write('{"ok":true}')
end

function action_run()
	local token = luci.http.formvalue("token")
	local ctx = luci.dispatcher.context
	if not token or not ctx or token ~= ctx.authtoken then
		luci.http.status(403, "Forbidden")
		luci.http.write("forbidden")
		return
	end

	if is_running() then
		luci.http.prepare_content("application/json")
		luci.http.write('{"ok":false,"msg":"已有更新任务在运行"}')
		return
	end

	-- 后台跑：逐频道测速可能几十分钟，不能阻塞 HTTP
	exec("nohup /bin/sh " .. RUN_SCRIPT .. " >/dev/null 2>&1 &")

	luci.http.prepare_content("application/json")
	luci.http.write('{"ok":true,"msg":"更新已在后台启动"}')
end
