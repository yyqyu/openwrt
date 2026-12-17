module("luci.controller.admin.openwrt-update", package.seeall)

function index()
	entry({"admin", "system", "openwrt-update"}, call("action_status"), _("在线更新"), 90).dependent = true
	entry({"admin", "system", "openwrt-update", "check"}, call("action_check")).leaf = true
	entry({"admin", "system", "openwrt-update", "do"}, call("action_update")).leaf = true
end

local function readfile(path)
	local f = io.open(path, "r")
	if not f then return "" end
	local s = f:read("*a"); f:close()
	return s
end

local function cur_version()
	return (readfile("/etc/openwrt_release"):match("DISTRIB_REVISION='([^']*)'")) or "unknown"
end

local function repo()
	return readfile("/etc/openwrt-update.repo"):gsub("%s+$", "")
end

function action_status()
	luci.template.render("openwrt-update/status", {
		cur = cur_version(),
		repo = repo(),
		updating = luci.util.exec("pgrep -f '/usr/bin/openwrt-update' >/dev/null && echo yes"):match("yes") and true or false
	})
end

function action_check()
	luci.http.prepare_content("text/plain")
	local out = luci.util.exec("/usr/bin/openwrt-update --check 2>&1")
	luci.http.write(out)
end

function action_update()
	-- 用 nohup 后台跑，避免升级过程中 HTTP 连接中断导致命令被杀
	luci.util.exec("nohup /usr/bin/openwrt-update >/tmp/openwrt-update.luci.log 2>&1 &")
	luci.http.prepare_content("application/json")
	luci.http.write('{"ok":true,"msg":"更新已在后台启动"}')
end
