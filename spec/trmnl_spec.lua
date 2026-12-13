--[[--
Runs inside KOReader's busted suite. From a KOReader checkout with this plugin
and this spec symlinked in (plugins/trmnl.koplugin, spec/unit/trmnl_spec.lua):

    ./kodev test --busted front spec/front/unit/trmnl_spec.lua

Covers the /api/display outcomes that matter: the API reports device and token
problems as HTTP 200 with an error body, so "no image_url" is the only signal
the plugin gets, and it has to say something useful about it.
]]

describe("TRMNL display plugin", function()
    local TrmnlDisplay

    setup(function()
        require("commonrequire")
        require("ui/network/manager").afterWifiAction = function() end
        TrmnlDisplay = dofile("plugins/trmnl.koplugin/main.lua")
    end)

    -- Drives the real _performFetch with a canned API response and returns the
    -- message the user would have been shown.
    local function message_for(response, image_path, download_error, file_api_key)
        local seen
        local instance = setmetatable({
            settings              = { api_key = "typed-key" },
            loadApiKeyFromFile    = function() return file_api_key end,
            fetchScreenMetadata   = function() return response end,
            handleFetchError      = function(_, msg) seen = msg end,
            updateRefreshInterval = function() end,
            downloadImageIfNeeded = function() return image_path, download_error end,
            finalizeFetchSuccess  = function() end,
        }, { __index = TrmnlDisplay })

        instance:_performFetch()
        return seen
    end

    it("surfaces the server's error text", function()
        assert.is_equal("Screen not ready",
            message_for({ status = 500, error = "Screen not ready" }))
    end)

    it("points an unknown key at the settings where it was typed", function()
        assert.is_equal("Device not found: check the API key in TRMNL settings",
            message_for({ status = 500, error = "Device not found" }))
    end)

    it("points an unknown key at apikey.txt when the key came from that file", function()
        assert.is_equal("Device not found: check the API key in apikey.txt",
            message_for({ status = 500, error = "Device not found" }, nil, nil, "typed-key"))
    end)

    describe("apikey.txt", function()
        local function key_from_file(content)
            local dir = os.tmpname() .. "-trmnl/"
            os.execute("mkdir -p " .. dir)
            local file = io.open(dir .. "apikey.txt", "w")
            file:write(content)
            file:close()
            local instance = setmetatable({ getPluginDir = function() return dir end }, { __index = TrmnlDisplay })
            return instance:loadApiKeyFromFile()
        end

        it("loads the key with surrounding whitespace removed", function()
            assert.is_equal("abc123", key_from_file("  abc123\n"))
        end)

        it("ignores the placeholder the download ships with", function()
            assert.is_nil(key_from_file("apikey.txt\n"))
        end)
    end)

    it("falls back to the status when the body carries no error text", function()
        assert.is_equal("status 500", message_for({ status = 500 }))
    end)

    it("stays generic when the request itself failed", function()
        assert.is_equal("Failed to fetch screen metadata", message_for(nil))
    end)

    it("stays generic for an empty body", function()
        assert.is_equal("Failed to fetch screen metadata", message_for({}))
    end)

    it("leaves download failures to the download path", function()
        assert.is_equal("Failed to download image",
            message_for({ image_url = "https://example.invalid/a.png" }, nil))
    end)

    it("says why the image download failed", function()
        assert.is_equal("Failed to download image: host not found",
            message_for({ image_url = "http://truenas.local/a.png" }, nil, "host not found"))
    end)

    -- Captures the headers of a real fetchScreenMetadata call by standing in for
    -- the HTTPS transport. The response never parses, which is fine - only the
    -- outgoing request is under test.
    local function headers_for(settings, detected_mac, rssi, special_function)
        local captured
        local real_https = package.loaded["ssl.https"]
        package.loaded["ssl.https"] = {
            request = function(request) captured = request; return 1, 200 end,
        }

        settings.api_key = "test-key"
        settings.base_url = "https://example.invalid"
        local instance = setmetatable({
            settings      = settings,
            getMacAddress = function() return detected_mac end,
            getRssi       = function() return rssi end,
            showError     = function() end,
        }, { __index = TrmnlDisplay })

        instance:fetchScreenMetadata(special_function)
        package.loaded["ssl.https"] = real_https
        return captured.headers
    end

    it("leaves out Special-Function on a plain refresh", function()
        assert.is_nil(headers_for({}, nil)["Special-Function"])
    end)

    it("sends the requested playlist move as Special-Function", function()
        assert.is_equal("screen_backward", headers_for({}, nil, nil, "screen_backward")["Special-Function"])
    end)

    it("sends the detected MAC under the ID header by default", function()
        assert.is_equal("AA:BB:CC:DD:EE:FF", headers_for({}, "AA:BB:CC:DD:EE:FF")["ID"])
    end)

    it("omits the header entirely when no MAC can be detected", function()
        assert.is_nil(headers_for({}, nil)["ID"])
    end)

    it("prefers a manually configured MAC over the detected one", function()
        local headers = headers_for({ mac_address = "11:22:33:44:55:66" }, "AA:BB:CC:DD:EE:FF")
        assert.is_equal("11:22:33:44:55:66", headers["ID"])
    end)

    it("honours a custom header name for BYOS servers", function()
        local headers = headers_for({ mac_header_name = "MAC Address" }, "AA:BB:CC:DD:EE:FF")
        assert.is_equal("AA:BB:CC:DD:EE:FF", headers["MAC Address"])
        assert.is_nil(headers["ID"])
    end)

    it("shows one message saying why a request could not reach the server", function()
        local shown = {}
        local real_http = package.loaded["socket.http"]
        package.loaded["socket.http"] = {
            request = function() return nil, "host or service not provided, or not known" end,
        }
        local instance = setmetatable({
            settings  = { api_key = "test-key", base_url = "http://truenas.local:4567" },
            auto_refresh_enabled = true,
            retry_manager = { count = 1, getDelay = function() return 120 end },
            showError = function(_, message) table.insert(shown, message) end,
        }, { __index = TrmnlDisplay })

        instance:_performFetch()
        package.loaded["socket.http"] = real_http
        assert.same({ "Failed to reach the server: host or service not provided, or not known. Will retry in 120 seconds." }, shown)
    end)

    describe("auto-refresh", function()
        local NetworkMgr, UIManager

        setup(function()
            NetworkMgr = require("ui/network/manager")
            UIManager = require("ui/uimanager")
        end)

        local function is_scheduled(task)
            for _, item in ipairs(UIManager._task_queue) do
                if item.action == task then return true end
            end
            return false
        end

        it("books the next attempt when Wi-Fi never connects", function()
            -- A failed connection drops the callback, which is what this stub does.
            stub(NetworkMgr, "runWhenConnected")
            local instance = setmetatable({
                auto_refresh_enabled = true,
                retry_manager = { increment = function() return 120 end },
                refresh_task = function() end,
            }, { __index = TrmnlDisplay })

            instance:fetchAndDisplay()
            NetworkMgr.runWhenConnected:revert()
            local scheduled = is_scheduled(instance.refresh_task)
            UIManager:unschedule(instance.refresh_task)
            assert.is_true(scheduled)
        end)

        it("books the next refresh when Wi-Fi restores itself after sleep", function()
            local Device = require("device")
            stub(Device, "hasWifiRestore", true)
            local wifi_was_on, auto_restore = NetworkMgr.wifi_was_on, G_reader_settings:readSetting("auto_restore_wifi")
            NetworkMgr.wifi_was_on = true
            G_reader_settings:saveSetting("auto_restore_wifi", true)
            local instance = setmetatable({
                auto_refresh_enabled = true,
                settings = { refresh_interval = 900 },
                refresh_task = function() end,
            }, { __index = TrmnlDisplay })

            instance:onResume()
            Device.hasWifiRestore:revert()
            NetworkMgr.wifi_was_on = wifi_was_on
            G_reader_settings:saveSetting("auto_restore_wifi", auto_restore)
            local scheduled = is_scheduled(instance.refresh_task)
            UIManager:unschedule(instance.refresh_task)
            assert.is_true(scheduled)
        end)
    end)

    it("identifies the running plugin version even when old settings saved another", function()
        local headers = headers_for({ user_agent = "trmnl-display/0.1.0-koreader" }, nil, nil)
        assert.is_equal(TrmnlDisplay.USER_AGENT, headers["User-Agent"])
    end)

    it("sends the measured signal level", function()
        assert.is_equal("-56", headers_for({}, nil, -56)["rssi"])
    end)

    it("omits rssi when the signal level is unknown", function()
        assert.is_nil(headers_for({}, nil, nil)["rssi"])
    end)

    local function charging_header(charging)
        local Device = require("device")
        stub(Device, "getPowerDevice", { getCapacity = function() return 80 end, isCharging = function() return charging end })
        local headers = headers_for({}, nil, nil)
        Device.getPowerDevice:revert()
        return headers["battery-charging"]
    end

    it("sends 1 when the battery is charging", function()
        assert.is_equal("1", charging_header(true))
    end)

    it("sends 0 when the battery is not charging", function()
        assert.is_equal("0", charging_header(false))
    end)

    describe("getRssi", function()
        local function rssi_from(level)
            local path = os.tmpname()
            local file = io.open(path, "w")
            file:write("Inter-| sta-|   Quality        |   Discarded packets               | Missed | WE\n",
                       " face | tus | link level noise |  nwid  crypt   frag  retry   misc | beacon | 22\n",
                       " wlan0: 0000   54.  " .. level .. ".  -256        0      0      0      0      0        0\n")
            file:close()
            local rssi = TrmnlDisplay:getRssi(path)
            os.remove(path)
            return rssi
        end

        it("reads the wireless interface level in dBm", function()
            assert.is_equal(-56, rssi_from("-56"))
        end)

        it("reads an unsigned level as dBm, as older Kindle drivers report it", function()
            -- Kindle Paperwhite 1 (AR6000): 192 is -64 dBm, which iwconfig shows.
            assert.is_equal(-64, rssi_from("192"))
        end)

        it("ignores a level too small to be dBm", function()
            assert.is_nil(rssi_from("31"))
        end)

        it("returns nil without wireless statistics", function()
            assert.is_nil(TrmnlDisplay:getRssi("/nonexistent/wireless"))
        end)
    end)

    describe("request timeouts", function()
        local socketutil

        setup(function()
            socketutil = require("socketutil")
        end)

        local function block_timeout_during(call)
            local seen
            local real_http = package.loaded["socket.http"]
            package.loaded["socket.http"] = {
                request = function() seen = socketutil.block_timeout; return nil, "timeout" end,
            }
            call(setmetatable({
                settings  = { api_key = "test-key", base_url = "http://example.invalid" },
                showError = function() end,
            }, { __index = TrmnlDisplay }))
            package.loaded["socket.http"] = real_http
            return seen
        end

        it("bounds the screen request", function()
            assert.is_equal(socketutil.LARGE_BLOCK_TIMEOUT,
                block_timeout_during(function(instance) instance:fetchScreenMetadata() end))
        end)

        it("bounds the image download", function()
            local path = os.tmpname()
            local timeout = block_timeout_during(function(instance)
                instance:downloadImage("http://example.invalid/a.png", path)
            end)
            os.remove(path)
            assert.is_equal(socketutil.FILE_BLOCK_TIMEOUT, timeout)
        end)

        it("restores the default timeout afterwards", function()
            block_timeout_during(function(instance) instance:fetchScreenMetadata() end)
            assert.is_equal(socketutil.DEFAULT_BLOCK_TIMEOUT, socketutil.block_timeout)
        end)
    end)

    describe("dashboard gestures", function()
        local Device, Geom, RenderImage, UIManager

        setup(function()
            Device = require("device")
            Geom = require("ui/geometry")
            RenderImage = require("ui/renderimage")
            UIManager = require("ui/uimanager")
        end)

        before_each(function()
            stub(Device, "isTouchDevice", true)
            stub(Device, "hasKeys", true)
            stub(RenderImage, "renderImageFile", function()
                return require("ffi/blitbuffer").new(Device.screen:getWidth(), Device.screen:getHeight())
            end)
            stub(UIManager, "show")
            stub(UIManager, "close")
            stub(UIManager, "setDirty")
        end)

        after_each(function()
            Device.isTouchDevice:revert()
            Device.hasKeys:revert()
            RenderImage.renderImageFile:revert()
            UIManager.show:revert()
            UIManager.close:revert()
            UIManager.setDirty:revert()
        end)

        local function dashboard(close_gesture)
            local instance = setmetatable({
                settings = { close_gesture = close_gesture },
                fetches = 0,
                onTrmnlFetch = function(self) self.fetches = self.fetches + 1 end,
            }, { __index = TrmnlDisplay })
            instance:displayImage("dashboard.png")
            return instance
        end

        local function send(instance, ges)
            instance.image_widget:onGesture({ ges = ges, pos = Geom:new{ x = 10, y = 10 } })
        end

        it("stops refreshing when the dashboard is closed", function()
            local instance = dashboard(nil)
            instance.auto_refresh_enabled = true
            send(instance, "tap")
            assert.is_false(instance.auto_refresh_enabled)
        end)

        it("closes on tap for installs without the setting", function()
            local instance = dashboard(nil)
            send(instance, "tap")
            assert.is_nil(instance.image_widget)
        end)

        it("fetches a new screen on tap and stays open when hold closes it", function()
            local instance = dashboard("hold")
            send(instance, "tap")
            assert.is_equal(1, instance.fetches)
            assert.is_not_nil(instance.image_widget)
        end)

        it("closes on hold when hold is the close gesture", function()
            local instance = dashboard("hold")
            send(instance, "hold")
            assert.is_nil(instance.image_widget)
        end)

        local function press(instance, key_name)
            local Key = require("device/key")
            instance.image_widget:onKeyPress(Key:new(key_name, {}))
        end

        it("fetches the next screen on a page key and stays open", function()
            local instance = dashboard(nil)
            press(instance, "RPgFwd")
            assert.is_equal(1, instance.fetches)
            assert.is_not_nil(instance.image_widget)
        end)

        it("closes on any other key", function()
            local instance = dashboard(nil)
            press(instance, "Back")
            assert.is_nil(instance.image_widget)
        end)

        describe("with tap navigation", function()
            local function navigating()
                local instance = setmetatable({
                    settings = { tap_navigation = true },
                    fetches = 0,
                    moves = {},
                    onTrmnlFetch = function(self) self.fetches = self.fetches + 1 end,
                    onTrmnlNavigate = function(self, special_function)
                        table.insert(self.moves, special_function)
                    end,
                }, { __index = TrmnlDisplay })
                instance:displayImage("dashboard.png")
                return instance
            end

            local function tap_at(instance, x)
                instance.image_widget:onGesture({ ges = "tap", pos = Geom:new{ x = x, y = 10 } })
            end

            it("asks for the previous screen on a left tap", function()
                local instance = navigating()
                tap_at(instance, 10)
                assert.are.same({ "screen_backward" }, instance.moves)
                assert.is_not_nil(instance.image_widget)
            end)

            it("asks for the next screen on a right tap", function()
                local instance = navigating()
                tap_at(instance, Device.screen:getWidth() - 10)
                assert.are.same({ "screen_forward" }, instance.moves)
                assert.is_not_nil(instance.image_widget)
            end)

            it("closes on hold", function()
                local instance = navigating()
                send(instance, "hold")
                assert.is_nil(instance.image_widget)
            end)

            it("maps the page keys to next and previous", function()
                local instance = navigating()
                press(instance, "RPgFwd")
                press(instance, "RPgBack")
                assert.are.same({ "screen_forward", "screen_backward" }, instance.moves)
                assert.is_equal(0, instance.fetches)
            end)

            it("is switched on from the menu", function()
                local instance = setmetatable({ settings = {}, saveSettings = function() end },
                    { __index = TrmnlDisplay })
                local menu = {}
                instance:addToMainMenu(menu)
                for _, item in ipairs(menu.trmnl.sub_item_table) do
                    if item.text == "Dashboard gestures" then
                        for _, sub in ipairs(item.sub_item_table) do
                            if sub.text == "Tap left or right to change screen" then sub.callback() end
                        end
                    end
                end
                assert.is_true(instance.settings.tap_navigation)
            end)
        end)

        it("goes back to tap closing when chosen from the menu", function()
            local instance = setmetatable({ settings = { close_gesture = "hold" }, saveSettings = function() end },
                { __index = TrmnlDisplay })
            local menu = {}
            instance:addToMainMenu(menu)
            for _, item in ipairs(menu.trmnl.sub_item_table) do
                if item.text == "Dashboard gestures" then item.sub_item_table[1].callback() end
            end
            instance:displayImage("dashboard.png")
            send(instance, "tap")
            assert.is_nil(instance.image_widget)
        end)
    end)

    it("follows the server's refresh rate", function()
        local instance = setmetatable({ settings = { refresh_interval = 1800 }, saveSettings = function() end },
            { __index = TrmnlDisplay })
        instance:updateRefreshInterval({ refresh_rate = 600 })
        assert.is_equal(600, instance.settings.refresh_interval)
    end)

    it("saves each connection setting from the form", function()
        local UIManager = require("ui/uimanager")
        stub(UIManager, "show")
        stub(UIManager, "close")
        local instance = setmetatable({
            settings = {}, getMacAddress = function() return nil end,
            saveSettings = function() end, showInfo = function() end,
        }, { __index = TrmnlDisplay })
        instance:showConfigDialog()
        local typed = { "key-123", "http://192.168.1.7:2300", "MAC", "AA:BB:CC:DD:EE:FF" }
        for index, text in ipairs(typed) do instance.config_dialog.input_fields[index]:setText(text) end
        for _, row in ipairs(instance.config_dialog.buttons) do
            for _, button in ipairs(row) do if button.text == "Save" then button.callback() end end
        end
        UIManager.show:revert()
        UIManager.close:revert()
        assert.same({ "key-123", "http://192.168.1.7:2300", "MAC", "AA:BB:CC:DD:EE:FF" },
            { instance.settings.api_key, instance.settings.base_url, instance.settings.mac_header_name, instance.settings.mac_address })
    end)

    it("puts itself first in the Tools tab, once", function()
        TrmnlDisplay:pinToTopOfTools()
        TrmnlDisplay:pinToTopOfTools()
        for _, order_module in ipairs({ "ui/elements/filemanager_menu_order", "ui/elements/reader_menu_order" }) do
            local tools = require(order_module).tools
            local count = 0
            for _, id in ipairs(tools) do if id == "trmnl" then count = count + 1 end end
            assert.same({ "trmnl", 1 }, { tools[1], count })
        end
    end)

    describe("screens on disk", function()
        local DataStorage, lfs, data_dir

        setup(function()
            DataStorage = require("datastorage")
            lfs = require("libs/libkoreader-lfs")
        end)

        before_each(function()
            data_dir = os.tmpname()
            os.remove(data_dir)
            lfs.mkdir(data_dir)
            stub(DataStorage, "getDataDir", data_dir)
        end)

        after_each(function()
            DataStorage.getDataDir:revert()
            os.execute("rm -rf '" .. data_dir .. "'")
        end)

        local function files_in(dir)
            local names = {}
            for name in lfs.dir(dir) do
                if name ~= "." and name ~= ".." then table.insert(names, name) end
            end
            table.sort(names)
            return names
        end

        local function touch(path) local file = io.open(path, "w"); file:write("png"); file:close() end

        it("keeps only the newest screen", function()
            local instance = setmetatable({
                showProgress = function() end,
                downloadImage = function(_, _, path) touch(path) return true end,
            }, { __index = TrmnlDisplay })
            instance:downloadImageIfNeeded({ image_url = "https://example.invalid/1", filename = "plugin-ab12-1" })
            instance:downloadImageIfNeeded({ image_url = "https://example.invalid/2", filename = "plugin-ab12-2" })
            assert.same({ "plugin-ab12-2.png" }, files_in(data_dir .. "/trmnl-screens"))
        end)

        it("clears screens older versions left in the data folder and nothing else", function()
            for _, name in ipairs({ "plugin-ab12cd-1761612285.png", "trmnl_screen.png", "notes.png" }) do
                touch(data_dir .. "/" .. name)
            end
            TrmnlDisplay:removeScreensLeftByOlderVersions()
            assert.same({ "notes.png" }, files_in(data_dir))
        end)
    end)
end)
