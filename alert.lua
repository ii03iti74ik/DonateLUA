obs = obslua
local ffi = require("ffi")

ffi.cdef[[
    typedef struct { unsigned long val; } ulong_box_t;
    void* InternetOpenA(const char* lpszAgent, unsigned long dwAccessType, const char* lpszProxy, const char* lpszProxyBypass, unsigned long dwFlags);
    void* InternetOpenUrlA(void* hInternet, const char* lpszUrl, const char* lpszHeaders, unsigned long dwHeadersLength, unsigned long dwFlags, uintptr_t dwContext);
    int InternetReadFile(void* hFile, void* lpBuffer, unsigned long dwNumberOfBytesToRead, unsigned long* lpdwNumberOfBytesRead);
    int InternetSetOptionA(void* hInternet, unsigned long dwOption, void* lpBuffer, unsigned long dwBufferLength);
    int InternetCloseHandle(void* hInternet);
    unsigned long GetLastError();
]]

local wininet = ffi.load("wininet")
local kernel32 = ffi.load("kernel32")

-- === СЕТЕВЫЕ НАСТРОЙКИ ===
local API_HOST           = "api.trongrid.io" -- Впишите сюда: api.trongrid.io
local USDT_CONTRACT      = "TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t"
local BUF_SIZE           = 8192
local MAX_DB_RECORDS     = 200 -- Максимум записей в explorer_db.json

-- === ПАРАМЕТРЫ ИЗ ИНТЕРФЕЙСА OBS ===
local cfg_address        = ""
local cfg_api_key        = ""
local cfg_interval_sec   = 30
local cfg_min_donation   = 9
local cfg_alert_duration = 9
local cfg_goal_title     = ""
local cfg_goal_target    = 100

-- === СОСТОЯНИЕ СКРИПТА ===
local last_top_txid      = nil
local balance_initialized = false
local startup_synced      = false
local current_balance    = 0.0
local is_checking        = false

local explorer_db        = {} -- Массив записей { txid, amount, type, alerted, timestamp, time_str }
local explorer_map       = {} -- Быстрый поиск по txid
local alerts_queue       = {} -- Очередь активных уведомлений для HTML

local data_file_path     = ""
local db_file_path       = ""

function escape_json(str)
    str = tostring(str or "")
    str = string.gsub(str, "\\", "\\\\")
    str = string.gsub(str, '"', '\\"')
    str = string.gsub(str, "\n", " ")
    str = string.gsub(str, "\r", "")
    return str
end

function format_timestamp(ms)
    local sec = math.floor((tonumber(ms) or (os.time() * 1000)) / 1000)
    return os.date("%d.%m.%Y %H:%M:%S", sec), sec
end

-- === РАБОТА С БАЗОЙ EXPLORER_DB.JSON ===

function save_explorer_db()
    if db_file_path == "" then return end

    local lines = {}
    for _, rec in ipairs(explorer_db) do
        table.insert(lines, string.format(
            '  {\n    "txid": "%s",\n    "amount": %.4f,\n    "type": "%s",\n    "alerted": %s,\n    "timestamp": %d,\n    "time_str": "%s"\n  }',
            escape_json(rec.txid),
            rec.amount,
            escape_json(rec.type),
            rec.alerted and "true" or "false",
            rec.timestamp,
            escape_json(rec.time_str)
        ))
    end

    local json_text = "[\n" .. table.concat(lines, ",\n") .. "\n]"
    local file = io.open(db_file_path, "w")
    if file then
        file:write(json_text)
        file:close()
    else
        obs.script_log(obs.LOG_ERROR, "Не удалось сохранить explorer_db.json")
    end

    -- Дублируем данные в JS-файл для чтения из док-панели OBS без CORS-блокировок
    local js_path = string.gsub(db_file_path, "explorer_db%.json$", "explorer_data.js")
    local js_file = io.open(js_path, "w")
    if js_file then
        js_file:write("window.EXPLORER_DB = " .. json_text .. ";")
        js_file:close()
    end
end

function load_explorer_db()
    explorer_db = {}
    explorer_map = {}
    if db_file_path == "" then return end

    local file = io.open(db_file_path, "r")
    if not file then return end
    local content = file:read("*a")
    file:close()

    if not content or content == "" then return end

    for block in string.gmatch(content, "{(.-)}") do
        local txid = string.match(block, '"txid"%s*:%s*"([^"]+)"')
        local amount = tonumber(string.match(block, '"amount"%s*:%s*([%d%.]+)'))
        local rtype = string.match(block, '"type"%s*:%s*"([^"]+)"')
        local alerted_str = string.match(block, '"alerted"%s*:%s*(%a+)')
        local ts = tonumber(string.match(block, '"timestamp"%s*:%s*(%d+)'))
        local tstr = string.match(block, '"time_str"%s*:%s*"([^"]+)"')

        if txid and amount then
            local rec = {
                txid = txid,
                amount = amount,
                type = rtype or (amount >= cfg_min_donation and "donation" or "spam"),
                alerted = (alerted_str == "true"),
                timestamp = ts or os.time(),
                time_str = tstr or os.date("%d.%m.%Y %H:%M:%S")
            }
            table.insert(explorer_db, rec)
            explorer_map[txid] = rec
        end
    end

    if #explorer_db > 0 then
        last_top_txid = explorer_db[1].txid
        obs.script_log(obs.LOG_INFO, string.format("Загружено записей из explorer_db.json: %d", #explorer_db))
    end
end

function add_to_explorer_db(txid, amount, block_ts_ms, is_silent_sync)
    if explorer_map[txid] then return false end

    local is_donation = (amount >= cfg_min_donation - 0.0001)
    local rtype = is_donation and "donation" or "spam"
    local time_str, sec = format_timestamp(block_ts_ms)

    -- Для донатов отрезаем всё после точки (без округления), для спама оставляем точную сумму
    local saved_amount = is_donation and math.floor(amount) or amount

    local rec = {
        txid = txid,
        amount = saved_amount,
        type = rtype,
        alerted = true,
        timestamp = sec,
        time_str = time_str
    }

    table.insert(explorer_db, 1, rec)
    explorer_map[txid] = rec

    while #explorer_db > MAX_DB_RECORDS do
        local removed = table.remove(explorer_db)
        if removed then explorer_map[removed.txid] = nil end
    end

    if is_donation and not is_silent_sync then
        enqueue_alert(txid, saved_amount)
    elseif not is_donation then
        obs.script_log(obs.LOG_INFO, string.format("[SPAM в базу] %.4f USD (%s)", amount, time_str))
    else
        obs.script_log(obs.LOG_INFO, string.format("[ИСТОРИЯ при старте] +%s USD (%s) — сохранен без алерта", format_int_spaces(saved_amount), time_str))
    end

    return true
end

-- === СОХРАНЕНИЕ ДАННЫХ ДЛЯ HTML-ВИДЖЕТА ===

function save_state_to_html()
    if data_file_path == "" then return end

    local items = {}
    for _, item in ipairs(alerts_queue) do
        table.insert(items, string.format('{ id: "%s", amount: "%s" }', escape_json(item.id), escape_json(item.amount)))
    end

    local js_content = string.format(
        'window.DONATION_QUEUE = [\n  %s\n];\nwindow.ALERT_SETTINGS = { durationMs: %d };\nwindow.GOAL_DATA = { title: "%s", current: %.2f, target: %d };',
        table.concat(items, ",\n  "),
        cfg_alert_duration * 1000,
        escape_json(cfg_goal_title),
        current_balance,
        cfg_goal_target
    )

    local file = io.open(data_file_path, "w")
    if file then
        file:write(js_content)
        file:close()
    end
end

function format_int_spaces(num)
    -- Строго отбрасываем всё после точки без округления (104.99 -> 104)
    local int_val = math.floor(tonumber(num) or 0)
    local formatted = tostring(int_val)
    while true do
        local k
        formatted, k = string.gsub(formatted, "^(-?%d+)(%d%d%d)", "%1 %2")
        if k == 0 then break end
    end
    return formatted
end

function enqueue_alert(tx_id, amount)
    local alert_str = "+" .. format_int_spaces(amount) .. " USD"

    table.insert(alerts_queue, { id = tx_id, amount = alert_str })
    if #alerts_queue > 50 then
        table.remove(alerts_queue, 1)
    end
    save_state_to_html()
    obs.script_log(obs.LOG_INFO, string.format("[ОЧЕРЕДЬ OBS] Добавлен донат %s (ID: %s)", alert_str, tx_id))
end

-- === СЕТЕВЫЕ ЗАПРОСЫ ===

function http_get(url, headers)
    local hInternet = wininet.InternetOpenA("Mozilla/5.0 (Windows NT 10.0; Win64; x64)", 0, nil, nil, 0)
    if hInternet == nil then return nil end

    local timeout = ffi.new("ulong_box_t", { 12000 })
    wininet.InternetSetOptionA(hInternet, 2, timeout, 4)
    wininet.InternetSetOptionA(hInternet, 5, timeout, 4)
    wininet.InternetSetOptionA(hInternet, 6, timeout, 4)

    local hUrl = wininet.InternetOpenUrlA(hInternet, url, headers, #headers, 0x84800200, 0)
    if hUrl == nil then
        local err = kernel32.GetLastError()
        obs.script_log(obs.LOG_WARNING, string.format("Сбой сети (код %d). Повторим в следующем цикле.", tonumber(err)))
        wininet.InternetCloseHandle(hInternet)
        return nil
    end

    local chunks = {}
    local buffer = ffi.new("char[?]", BUF_SIZE)
    local bytesRead = ffi.new("ulong_box_t", { 0 })
    local bytesReadPtr = ffi.cast("unsigned long*", bytesRead)

    while true do
        local ok = wininet.InternetReadFile(hUrl, buffer, BUF_SIZE, bytesReadPtr)
        if ok == 0 or bytesRead.val == 0 then
            break
        end
        table.insert(chunks, ffi.string(buffer, bytesRead.val))
    end

    wininet.InternetCloseHandle(hUrl)
    wininet.InternetCloseHandle(hInternet)

    return table.concat(chunks)
end

function get_headers()
    local headers = "Accept: application/json\r\nConnection: close\r\n"
    if cfg_api_key ~= "" then
        headers = headers .. "TRON-PRO-API-KEY: " .. cfg_api_key .. "\r\n"
    end
    return headers
end

function update_wallet_balance()
    if cfg_address == "" or #cfg_address < 30 then return end

    local url = "https://" .. API_HOST .. "/v1/accounts/" .. cfg_address .. "/trc20/balance"
    local result = http_get(url, get_headers())
    if not result or result == "" then return end

    local pattern = '"' .. USDT_CONTRACT .. '"%s*:%s*"(%d+)"'
    local raw_val = string.match(result, pattern)
    if raw_val then
        current_balance = tonumber(raw_val) / 1000000
        save_state_to_html()
        obs.script_log(obs.LOG_INFO, string.format("Баланс для полоски сбора обновлен: %.2f USDT", current_balance))
    end
end

-- === ЭТАП 2: ЗАГРУЗКА 10 ВХОДЯЩИХ И ЗАПИСЬ В EXPLORER ===

function stage2_fetch_transactions(is_silent_sync)
    local url = "https://" .. API_HOST .. "/v1/accounts/" .. cfg_address .. "/transactions/trc20?only_to=true&limit=10&contract_address=" .. USDT_CONTRACT
    local result = http_get(url, get_headers())
    if not result or result == "" then return false end

    local found_list = {}
    -- Парсим transaction_id, block_timestamp и value из каждого объекта транзакции
    for txid, ts, val in string.gmatch(result, '"transaction_id"%s*:%s*"([^"]+)".-"block_timestamp"%s*:%s*(%d+).-"value"%s*:%s*"(%d+)"') do
        table.insert(found_list, {
            txid = txid,
            timestamp_ms = tonumber(ts),
            amount = tonumber(val) / 1000000
        })
    end

    if #found_list == 0 then return false end

    -- Обновляем верхний маркер для Этапа 1
    last_top_txid = found_list[1].txid

    -- Идем от старых к новым (снизу вверх), чтобы сохранить правильный порядок времени
    local db_changed = false
    for i = #found_list, 1, -1 do
        local tx = found_list[i]
        if add_to_explorer_db(tx.txid, tx.amount, tx.timestamp_ms, is_silent_sync) then
            db_changed = true
        end
    end

    if db_changed then
        save_explorer_db()
        update_wallet_balance()
    end

    return true
end

-- === ЭТАП 1: ЛЕГКИЙ ДАТЧИК (LIMIT=1) ===

function stage1_check_loop()
    if is_checking then return end
    if cfg_address == "" or #cfg_address < 30 then return end
    is_checking = true

    -- При старте OBS или очистке базы -> тихо синхронизируем 10 последних в explorer_db.json без алертов
    if not startup_synced then
        startup_synced = true
        obs.script_log(obs.LOG_INFO, "Тихая синхронизация последних 10 входящих при запуске...")
        stage2_fetch_transactions(true)
        is_checking = false
        return
    end

    -- Этап 1: запрашиваем строго 1 последнюю входящую транзакцию
    local url = "https://" .. API_HOST .. "/v1/accounts/" .. cfg_address .. "/transactions/trc20?only_to=true&limit=1&contract_address=" .. USDT_CONTRACT
    local result = http_get(url, get_headers())
    if not result or result == "" then
        is_checking = false
        return
    end

    local latest_txid = string.match(result, '"transaction_id"%s*:%s*"([^"]+)"')
    if latest_txid and latest_txid ~= last_top_txid and not explorer_map[latest_txid] then
        obs.script_log(obs.LOG_INFO, "[ЭТАП 1 -> ЭТАП 2] Обнаружен новый входящий перевод! Загружаем список...")
        stage2_fetch_transactions(false)
    else
        obs.script_log(obs.LOG_INFO, "Проверка (limit=1): новых входящих нет.")
    end

    is_checking = false
end

-- === КНОПКИ УПРАВЛЕНИЯ В OBS ===

function on_clear_explorer_clicked(props, prop)
    explorer_db = {}
    explorer_map = {}
    alerts_queue = {}
    last_top_txid = nil
    startup_synced = false
    save_explorer_db()
    save_state_to_html()
    obs.script_log(obs.LOG_INFO, ">>> База explorer_db.json и очередь очищены. Запускаем тихую синхронизацию...")
    stage1_check_loop()
    return true
end

-- === ИНТЕРФЕЙС НАСТРОЕК В OBS ===

function script_properties()
    local props = obs.obs_properties_create()

    obs.obs_properties_add_text(props, "cfg_address", "Адрес в сети TRC20", obs.OBS_TEXT_DEFAULT)
    obs.obs_properties_add_text(props, "cfg_api_key", "API-ключ TronGrid (необязательно)", obs.OBS_TEXT_PASSWORD)

    local interval_list = obs.obs_properties_add_list(props, "cfg_interval_sec", "Интервал опроса баланса", obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_INT)
    obs.obs_property_list_add_int(interval_list, "15 секунд", 15)
    obs.obs_property_list_add_int(interval_list, "30 секунд", 30)
    obs.obs_property_list_add_int(interval_list, "60 секунд", 60)

    obs.obs_properties_add_int(props, "cfg_min_donation", "Минимальный донат (USD)", 1, 100000, 1)
    obs.obs_properties_add_int(props, "cfg_alert_duration", "Время показа уведомления (сек)", 1, 120, 1)

    obs.obs_properties_add_text(props, "cfg_goal_title", "Заголовок сбора", obs.OBS_TEXT_DEFAULT)
    obs.obs_properties_add_int(props, "cfg_goal_target", "Цель сбора (USD)", 1, 1000000, 1)

    obs.obs_properties_add_button(props, "btn_clear_db", "Обновить список последних донатов", on_clear_explorer_clicked)

    return props
end

function script_defaults(settings)
    obs.obs_data_set_default_string(settings, "cfg_address", "")
    obs.obs_data_set_default_string(settings, "cfg_api_key", "")
    obs.obs_data_set_default_int(settings, "cfg_interval_sec", 30)
    obs.obs_data_set_default_int(settings, "cfg_min_donation", 9)
    obs.obs_data_set_default_int(settings, "cfg_alert_duration", 9)
    obs.obs_data_set_default_string(settings, "cfg_goal_title", "")
    obs.obs_data_set_default_int(settings, "cfg_goal_target", 100)
end

function script_update(settings)
    local old_address  = cfg_address

    cfg_address        = obs.obs_data_get_string(settings, "cfg_address")
    cfg_api_key        = obs.obs_data_get_string(settings, "cfg_api_key")
    cfg_interval_sec   = obs.obs_data_get_int(settings, "cfg_interval_sec")
    cfg_min_donation   = obs.obs_data_get_int(settings, "cfg_min_donation")
    cfg_alert_duration = obs.obs_data_get_int(settings, "cfg_alert_duration")
    cfg_goal_title     = obs.obs_data_get_string(settings, "cfg_goal_title")
    cfg_goal_target    = obs.obs_data_get_int(settings, "cfg_goal_target")

    if cfg_interval_sec <= 0 then cfg_interval_sec = 30 end
    if cfg_min_donation < 1 then cfg_min_donation = 9 end
    if cfg_alert_duration < 1 then cfg_alert_duration = 9 end
    if cfg_goal_target < 1 then cfg_goal_target = 100 end

    if old_address ~= cfg_address and old_address ~= "" then
        last_top_txid = nil
        balance_initialized = false
        startup_synced = false
        explorer_db = {}
        explorer_map = {}
        save_explorer_db()
    end
    save_state_to_html()

    obs.timer_remove(stage1_check_loop)
    obs.timer_add(stage1_check_loop, cfg_interval_sec * 1000)

    if cfg_address ~= "" and not balance_initialized then
        balance_initialized = true
        update_wallet_balance()
    end

    if cfg_address ~= "" and not startup_synced then
        stage1_check_loop()
    end
end

function script_description()
    return "Виджет донатов с локальной базой и док панелью"
end

function script_load(settings)
    local base_dir = script_path()
    data_file_path = base_dir .. "alert_data.js"
    db_file_path   = base_dir .. "explorer_db.json"

    obs.script_log(obs.LOG_INFO, "База Explorer: " .. db_file_path)
    load_explorer_db()
    script_update(settings)
end
