module("luci.controller.admin.openwrt-update", package.seeall)

function index()
	entry({"admin", "system", "openwrt-update"}, call("action_status"), _("在线更新"), 90).dependent = true
	entry({"admin", "system", "openwrt-update", "check"}, call("action_check")).leaf = true
	entry({"admin", "system", "openwrt-update", "do"}, call("action_update")).leaf = true
	entry({"admin", "system", "openwrt-update", "settings"}, call("action_settings")).leaf = true
end

local function readfile(path)
	local f = io.open(path, "r")
	if not f then return "" end
	local s = f:read("*a"); f:close()
	return s
end

local function cur_version()
	-- 与 openwrt-update 脚本的版本比对保持同源：都读编译时写入的 /etc/firmware-version
	local v = readfile("/etc/firmware-version"):gsub("%s+$", "")
	return (v ~= "" and v) or "unknown"
end

local function repo()
	return readfile("/etc/openwrt-update.repo"):gsub("%s+$", "")
end

function action_status()
	luci.template.render("openwrt-update/status", {
		cur = cur_version(),
		repo = repo(),
		updating = luci.util.exec("pgrep -f '[o]penwrt-update' >/dev/null && echo yes"):match("yes") and true or false
	})
end

function action_check()
	luci.http.prepare_content("text/plain")
	-- 显式用 /bin/sh 调用，双保险：即使固件里脚本可执行位丢失也能跑
	local out = luci.util.exec("/bin/sh /usr/bin/openwrt-update --check 2>&1")
	luci.http.write(out)
end

function action_update()
	-- 用 nohup 后台跑，避免升级过程中 HTTP 连接中断导致命令被杀
	luci.util.exec("nohup /bin/sh /usr/bin/openwrt-update >/tmp/openwrt-update.luci.log 2>&1 &")
	luci.http.prepare_content("application/json")
	luci.http.write('{"ok":true,"msg":"更新已在后台启动"}')
end

function action_settings()
	luci.http.prepare_content("application/json")
	local uci = require("luci.model.uci").cursor()

	-- POST：保存设置（token 校验防 CSRF；镜像/代理均为显式 opt-in，默认直连）
	if (luci.http.getenv("REQUEST_METHOD") or "GET") == "POST" then
		local token = luci.http.formvalue("token") or ""
		if token ~= luci.dispatcher.context.authtoken then
			luci.http.write('{"ok":false,"msg":"token 校验失败，请刷新页面重试"}')
			return
		end
		local use_mirror = (luci.http.formvalue("use_mirror") == "1") and "1" or "0"
		local proxy_url = (luci.http.formvalue("proxy_url") or ""):gsub("^%s+", ""):gsub("%s+$", "")
		-- 严格校验代理地址：只允许 http(s):// 或 socks5:// + 安全字符集，防 shell/uci 注入
		if proxy_url ~= ""
			and not proxy_url:match("^https?://[%w%.:%-_/%~]+$")
			and not proxy_url:match("^socks5://[%w%.:%-_/%~]+$") then
			luci.http.write('{"ok":false,"msg":"代理地址格式无效（仅支持 http:// 或 socks5:// 开头）"}')
			return
		end
		if not uci:get("openwrt-update", "main") then
			uci:set("openwrt-update", "main", "main")  -- 段不存在则创建
		end
		uci:set("openwrt-update", "main", "use_mirror", use_mirror)
		uci:set("openwrt-update", "main", "proxy_url", proxy_url)
		uci:save("openwrt-update")
		uci:commit("openwrt-update")
	end

	local um = uci:get("openwrt-update", "main", "use_mirror") or "0"
	local pu = uci:get("openwrt-update", "main", "proxy_url") or ""
	luci.http.write(string.format('{"ok":true,"use_mirror":"%s","proxy_url":"%s"}', um, pu))
end
