-- DaFenQi implementation of the timeline subtitle search from Sunday映像.
local function frame_formatter(timeline)
    local rate = tonumber(tostring(timeline:GetSetting('timelineFrameRate')):match('^%d+%.?%d*'))
    local h, m, s, separator, f = (timeline:GetStartTimecode() or ''):match(
        '^(%d+):(%d+):(%d+)([:;])(%d+)$')
    local start = timeline:GetStartFrame()
    if not rate or rate < 1 or not h or not start then return nil end

    local fps = math.floor(rate + 0.5)
    local drop = 0
    local dropSetting = tostring(timeline:GetSetting('timelineDropFrameTimecode'))
    if separator == ';' or dropSetting == '1' or dropSetting == 'true' then
        if fps % 30 ~= 0 then return nil end
        drop = fps / 15
    end
    local startMinute = tonumber(h) * 60 + tonumber(m)
    local offset = (startMinute * 60 + tonumber(s)) * fps + tonumber(f)
    offset = offset - drop * (startMinute - math.floor(startMinute / 10)) - start
    local tenMinutes = fps * 600 - 9 * drop
    return function(frame)
        local position = math.floor(frame + offset) % (144 * tenMinutes)
        if drop > 0 then
            local skipped = math.max(0, math.floor((position % tenMinutes - drop) / (60 * fps - drop)))
            position = position + drop * (9 * math.floor(position / tenMinutes) + skipped)
        end
        return string.format('%02d:%02d:%02d%s%02d', math.floor(position / (3600 * fps)),
            math.floor(position / (60 * fps)) % 60, math.floor(position / fps) % 60,
            drop > 0 and ';' or ':', position % fps)
    end
end

local function quote(path)
    return "'" .. path:gsub("'", "'\\''") .. "'"
end

local function load_window_position(path, geometry)
    local file = path and io.open(path, 'r')
    if not file then return geometry end
    local saved = file:read(64) or ''
    file:close()
    local x, y = saved:match('^%s*([+-]?%d+)%s+([+-]?%d+)%s*$')
    x, y = tonumber(x), tonumber(y)
    if x and y and math.abs(x) <= 65536 and math.abs(y) <= 65536 then
        geometry[1], geometry[2] = x, y
    end
    return geometry
end

local function save_window_position(directory, path, geometry)
    if not path then return end
    local x, y = tonumber(geometry and geometry[1]), tonumber(geometry and geometry[2])
    if not (x and y and math.abs(x) <= 65536 and math.abs(y) <= 65536) then return end
    os.execute('/bin/mkdir -p ' .. quote(directory))
    local temp = path .. '.tmp'
    local file = assert(io.open(temp, 'w'))
    local written, writeError = file:write(string.format('%d %d\n', math.floor(x), math.floor(y)))
    local closed, closeError = file:close()
    local renamed, renameError
    if written and closed then renamed, renameError = os.rename(temp, path) end
    if not renamed then
        os.remove(temp)
        error(writeError or closeError or renameError)
    end
end

local arrowPath
local pageSize = 200
local batchSize = 512

local function main()
    local app = rawget(_G, 'resolve') or bmd.scriptapp('Resolve')
    local manager = assert(app:GetProjectManager(), '无法连接 Resolve。')
    local ui = app:Fusion().UIManager
    local windowID = 'DaFenQiSubtitleSearchV2'
    for _, window in pairs(ui:FindWindows(windowID) or {}) do
        if window.Visible and window.Enabled then
            window:Raise()
            return
        end
    end

    -- Same chevron pixels as the SRT panels, embedded for standalone installation.
    local arrow = table.concat({
        '89504e470d0a1a0a0000000d494844520000000e0000000a080600000084d96fc7',
        '000000514944415478da63b8f4f03b033998811a1a770171351ec5d55035281ab9',
        '80f83910ffc7a1b91a2af71caa16c546231c9a913519e1f223ba66ac9a70050eb',
        '266ac9af0852a4c33564d84a243128aa91b8f00e18e8d2847c8d00f0000000049',
        '454e44ae426082',
    })
    arrowPath = assert(os.tmpname(), '无法创建面板图标文件。')
    local icon = assert(io.open(arrowPath, 'wb'), '无法打开面板图标文件。')
    local written = icon:write((arrow:gsub('..', function(byte) return string.char(tonumber(byte, 16)) end)))
    local closed = icon:close()
    assert(written and closed, '无法写入面板图标。')
    local iconUrl = arrowPath:gsub('\\', '\\\\'):gsub('"', '\\"')
    local theme = ([[
        QWidget { background-color: #191f2c; color: #edf3ff; font-size: 13px; }
        QDialog, QMainWindow { background: qlineargradient(x1:0, y1:0, x2:1, y2:1,
            stop:0 #2b3c57, stop:0.55 #222a3a, stop:1 #171c28); }
        QLabel { background: transparent; border: none; }
        QPushButton, QComboBox, QLineEdit { background: qlineargradient(x1:0, y1:0, x2:0, y2:1,
            stop:0 #394860, stop:1 #2a3549); border: 1px solid #4b5d79; border-radius: 10px;
            padding: 6px 12px; min-height: 18px; }
        QPushButton:hover, QComboBox:hover, QLineEdit:focus { border-color: #88a4d2; }
        QPushButton:pressed { background: #222c40; }
        QPushButton:disabled, QComboBox:disabled { color: #8290a7; background: #263042; }
        QComboBox { padding-right: 34px; }
        QComboBox::drop-down { subcontrol-origin: border; subcontrol-position: top right;
            width: 28px; margin: 2px 2px 2px 0; border: none; background-color: rgba(38, 51, 74, 64);
            border-top-right-radius: 8px; border-bottom-right-radius: 8px; }
        QComboBox::down-arrow { image: url("@ARROW@"); width: 14px; height: 10px; }
        QComboBox QAbstractItemView { background: #29364d; color: #edf3ff; outline: 0;
            border: 1px solid #4b5d79; selection-background-color: #395b94; selection-color: #ffffff; }
        QComboBox QAbstractItemView::item { min-height: 24px; padding: 3px 7px; }
        QComboBox QAbstractItemView::item:hover { background: #344664; }
        QComboBox QAbstractItemView::item:selected { background: #395b94; color: #ffffff; }
        QTreeWidget { background: #222c3e; alternate-background-color: #29354a;
            border: 1px solid #465b79; border-radius: 11px; padding: 4px;
            selection-background-color: #395b94; selection-color: #fff; }
        QTreeWidget::item { min-height: 26px; padding: 3px 7px; }
        QHeaderView::section { background: #33435c; color: #d3e0f5;
            border: none; border-bottom: 1px solid #4e607c; padding: 6px 7px; font-weight: bold; }
        QScrollBar:horizontal { background: #222c3e; border: none; height: 10px; margin: 0; }
        QScrollBar:vertical { background: #222c3e; border: none; width: 10px; margin: 0; }
        QScrollBar::handle:horizontal { background: #536c94; border-radius: 4px; min-width: 26px; }
        QScrollBar::handle:vertical { background: #536c94; border-radius: 4px; min-height: 26px; }
        QScrollBar::handle:hover { background: #7592bc; }
        QScrollBar::add-line, QScrollBar::sub-line {
            background: transparent; border: none; width: 0; height: 0; }
        QScrollBar::add-page, QScrollBar::sub-page { background: transparent; }
    ]]):gsub('@ARROW@', function() return iconUrl end)
    local primary = [[
        QPushButton { background: qlineargradient(x1:0, y1:0, x2:0, y2:1, stop:0 #5188e9, stop:1 #325fc1);
            border-color: #6a9af1; border-radius: 12px; color: #ffffff; font-weight: bold; }
        QPushButton:hover { background: #5687e0; }
        QPushButton:pressed { background: #2b55a7; }
        QPushButton:disabled { background: #303e57; border-color: #4b5c77; color: #8290a7; }
    ]]
    local home = os.getenv('HOME')
    local prefsDir = home and home .. '/Library/Application Support/DaFenQi'
    local positionPath = prefsDir and prefsDir .. '/window-position-subtitle-search.txt'
    local geometry = load_window_position(positionPath, {180, 160, 670, 500})
    local dispatcher = bmd.UIDispatcher(ui)
    local window = dispatcher:AddWindow({
        ID = windowID, WindowTitle = '字幕检索', Geometry = geometry,
        WindowFlags = {Tool = true, WindowTitleHint = true, WindowCloseButtonHint = true},
        MinimumSize = {510, 390}, StyleSheet = theme,
        Events = {Close = true, Show = true, FocusOut = true, Leave = true},
    }, ui:VGroup({Spacing = 10}, {
        ui:Label{Text = '字幕检索', StyleSheet = 'font-size: 22px; font-weight: bold;', Weight = 0},
        ui:HGroup({Weight = 0, Spacing = 8}, {
            ui:Label{Text = '时间线', MinimumSize = {62, 0}, Weight = 0},
            ui:ComboBox{ID = 'Timeline', Weight = 1},
            ui:Label{Text = '字幕轨', Weight = 0},
            ui:ComboBox{ID = 'Track', Weight = 1},
        }),
        ui:HGroup({Weight = 0, Spacing = 8}, {
            ui:Label{Text = '关键词', MinimumSize = {62, 0}, Weight = 0},
            ui:LineEdit{ID = 'Query', PlaceholderText = '输入字幕文字或时间码',
                Events = {ReturnPressed = true, TextChanged = true}},
            ui:Button{ID = 'Search', Text = '检索', StyleSheet = primary, Weight = 0},
        }),
        ui:Tree{ID = 'Results', ColumnCount = 2, RootIsDecorated = false, AlternatingRowColors = true,
            SelectionMode = 'SingleSelection', Events = {ItemDoubleClicked = true}},
        ui:Label{ID = 'Status', TextFormat = 'PlainText', WordWrap = true, MinimumSize = {0, 42},
            StyleSheet = 'QLabel {background: #27344a; color: #cad8ef; border: 1px solid #4b607f;'
                .. 'border-radius: 10px; padding: 6px 8px;}', Weight = 0},
        ui:HGroup({Weight = 0, Spacing = 8}, {
            ui:Button{ID = 'Close', Text = '关闭', Weight = 0},
            ui:HGap{0, 1},
            ui:Button{ID = 'Previous', Text = '上一页', Visible = false, Weight = 0},
            ui:Button{ID = 'Next', Text = '下一页', Visible = false, Weight = 0},
            ui:Button{ID = 'Go', Text = '转到所选字幕', Enabled = false, Weight = 0},
        }),
    }))
    window:SetAttribute('WA_QuitOnClose', false)
    local timerID = windowID .. arrowPath:match('[^/]+$'):gsub('[^%w]', '')
    local workTimer = ui:Timer{ID = timerID .. 'Work', Interval = 12, SingleShot = true}
    local hostTimer = ui:Timer{ID = timerID .. 'Host', Interval = 500}
    local items = window:GetItems()
    local tree = items.Results
    local header = tree:NewItem()
    header.Text[0] = '时间码'
    header.Text[1] = '字幕'
    tree:SetHeaderItem(header)
    tree.ColumnWidth[0] = 140
    tree.ColumnWidth[1] = 320

    local projectID, timelines = nil, {}
    local timelineID, trackNames = nil, nil
    local rows, resultTrack, resultQuery = {}, nil, nil
    local page, subtitleIndex = 1, nil
    local indexVersion = 0
    local job, failureHint, closing = nil, nil, false
    local refreshing = false

    local function clear_results()
        rows, resultTrack, resultQuery = {}, nil, nil
        page = 1
        tree:Clear()
        items.Previous.Visible, items.Next.Visible = false, false
        items.Go.Enabled = false
    end

    local function invalidate_index()
        subtitleIndex = nil
        indexVersion = indexVersion + 1
    end

    local function refresh_tracks(timeline)
        local id = timeline and timeline:GetUniqueId()
        local names = {}
        for index = 1, timeline and timeline:GetTrackCount('subtitle') or 0 do
            names[index] = timeline:GetTrackName('subtitle', index) or ''
        end
        if timelineID == id and trackNames and #trackNames == #names then
            local same = true
            for index, name in ipairs(names) do
                if trackNames[index] ~= name then same = false; break end
            end
            if same then return false end
        end

        local index = timelineID == id and items.Track.CurrentIndex or 0
        refreshing = true
        timelineID, trackNames = id, names
        invalidate_index()
        clear_results()
        items.Track:Clear()
        for i, name in ipairs(names) do
            items.Track:AddItem(name ~= '' and string.format('ST%d · %s', i, name) or 'ST' .. i)
        end
        if #names == 0 then items.Track:AddItem('没有字幕轨') end
        items.Track.CurrentIndex = index >= 0 and index < #names and index or 0
        items.Track.Enabled = #names > 0 and not job
        refreshing = false
        return true
    end

    local function refresh_source()
        local project = manager:GetCurrentProject()
        local id = project and project:GetUniqueId()
        local selected = projectID == id and timelines[items.Timeline.CurrentIndex + 1]
        local entries = {}
        for index = 1, project and project:GetTimelineCount() or 0 do
            local timeline = project:GetTimelineByIndex(index)
            if timeline then
                entries[#entries + 1] = {id = timeline:GetUniqueId(), name = timeline:GetName(), timeline = timeline}
            end
        end
        local changed = projectID ~= id or #timelines ~= #entries or not trackNames
        for index, entry in ipairs(entries) do
            local previous = timelines[index]
            if not previous or previous.id ~= entry.id or previous.name ~= entry.name then
                changed = true
                break
            end
        end
        projectID, timelines = id, entries
        if changed then
            local active = project and project:GetCurrentTimeline()
            local activeID = active and active:GetUniqueId()
            local selectedIndex, activeIndex
            refreshing = true
            items.Timeline:Clear()
            for index, entry in ipairs(entries) do
                items.Timeline:AddItem(entry.name)
                if selected and entry.id == selected.id then selectedIndex = index - 1 end
                if entry.id == activeID then activeIndex = index - 1 end
            end
            if #entries == 0 then items.Timeline:AddItem('没有时间线') end
            items.Timeline.CurrentIndex = selectedIndex or activeIndex or 0
            items.Timeline.Enabled = #entries > 0 and not job
            refreshing = false
        end

        local entry = timelines[items.Timeline.CurrentIndex + 1]
        local timeline = entry and entry.timeline
        local sourceChanged = refresh_tracks(timeline)
        return project, timeline, sourceChanged
    end

    local function show_search_hint()
        if not timelineID then
            items.Status.Text = '请先在项目中打开或创建时间线。'
        elseif #trackNames == 0 then
            items.Status.Text = '所选时间线没有可检索的字幕轨。'
        else
            items.Status.Text = '输入关键词后检索。留空可列出所选字幕轨。'
        end
    end

    local function selected_result()
        local selected = tree:SelectedItems() or {}
        local item = selected[1] or tree:CurrentItem()
        local index = item and tree:IndexOfTopLevelItem(item)
        if index and index >= 0 then return rows[(page - 1) * pageSize + index + 1] end
    end

    local function read_subtitles(timeline, track)
        if subtitleIndex and subtitleIndex.track == track then return subtitleIndex.clips end
        local version = indexVersion
        local clips = {}
        local source = timeline:GetItemListInTrack('subtitle', track) or {}
        if #source > batchSize then coroutine.yield() end
        local nextYield = os.clock() + 0.025
        for index, clip in ipairs(source) do
            clips[index] = {clip = clip, text = clip:GetName() or ''}
            if index % batchSize == 0 and os.clock() >= nextYield then
                coroutine.yield()
                nextYield = os.clock() + 0.025
            end
        end
        if version == indexVersion then
            subtitleIndex = {track = track, clips = clips}
        end
        return clips
    end

    local function show_page()
        tree:Clear()
        local resultItems = {}
        local first = (page - 1) * pageSize + 1
        for index = first, math.min(first + pageSize - 1, #rows) do
            local row = rows[index]
            local item = tree:NewItem()
            item.Text[0], item.Text[1] = row.timecode, row.text
            resultItems[#resultItems + 1] = item
        end
        tree:AddTopLevelItems(resultItems)
        resultItems[1].Selected = true
        items.Go.Enabled = true
        local pages = math.ceil(#rows / pageSize)
        items.Previous.Visible, items.Next.Visible = pages > 1, pages > 1
        items.Previous.Enabled, items.Next.Enabled = page > 1, page < pages
        if pages > 1 then
            items.Status.Text = string.format('找到 %d 条字幕 · 第 %d / %d 页', #rows, page, pages)
        else
            items.Status.Text = string.format('找到 %d 条字幕。双击结果可跳转。', #rows)
        end
    end

    local function show_busy(message)
        items.Status.Text = message
        items.Status:Repaint()
    end

    local function search_subtitles()
        local _, timeline = refresh_source()
        if not timeline or #trackNames == 0 then
            show_search_hint()
            return
        end
        local format = frame_formatter(timeline)
        if not format then
            items.Status.Text = '无法读取所选时间线的帧率或起始时间码。'
            return
        end
        resultTrack = items.Track.CurrentIndex + 1
        local query = items.Query.Text or ''
        resultQuery = query
        -- Only these characters can start a match in the timecode prefix.
        local searchTimecode = query:match('^[%d:; ]') ~= nil
        local subtitles = read_subtitles(timeline, resultTrack)
        local nextYield = os.clock() + 0.025
        for index, subtitle in ipairs(subtitles) do
            local text = subtitle.text
            if searchTimecode or text:find(query, 1, true) then
                local start = subtitle.start or subtitle.clip:GetStart()
                if start then
                    subtitle.start = start
                    local timecode = format(start)
                    if not searchTimecode or (timecode .. ' ' .. text):find(query, 1, true) then
                        rows[#rows + 1] = {clip = subtitle.clip, start = start, timecode = timecode, text = text}
                    end
                end
            end
            if index % batchSize == 0 and os.clock() >= nextYield then
                coroutine.yield()
                nextYield = os.clock() + 0.025
            end
        end
        table.sort(rows, function(left, right) return left.start < right.start end)
        if #rows == 0 then
            items.Status.Text = '没有找到匹配的字幕。'
            return
        end
        show_page()
    end

    local function set_working(working)
        items.Search.Enabled = not working
        items.Query.Enabled = not working
        items.Timeline.Enabled = not working and #timelines > 0
        items.Track.Enabled = not working and #trackNames > 0
    end

    local function start_work(task, status, failure)
        if job or closing then return end
        failureHint = failure
        job = coroutine.create(task)
        set_working(true)
        show_busy(status)
        workTimer:Start()
    end

    local function step_work()
        if not job or closing then return end
        local ok, message = coroutine.resume(job)
        if ok and coroutine.status(job) ~= 'dead' then
            workTimer:Start()
            return
        end
        job = nil
        set_working(false)
        if not ok then
            invalidate_index()
            clear_results()
            items.Status.Text = failureHint
            print('DaFenQi 字幕检索：' .. tostring(message))
        end
    end

    local function search()
        if job or closing then return end
        clear_results()
        start_work(search_subtitles, '正在检索中…', '检索失败，请重试。')
    end

    local function go_to_result()
        local project, timeline, sourceChanged = refresh_source()
        if not timeline or sourceChanged then
            show_search_hint()
            return
        end
        if resultQuery ~= (items.Query.Text or '') or resultTrack ~= items.Track.CurrentIndex + 1 then
            clear_results()
            items.Status.Text = '检索条件已变化，请重新检索。'
            return
        end
        local row = selected_result()
        if not row then return end
        local format = frame_formatter(timeline)
        local ok, clipID = pcall(function() return row.clip:GetUniqueId() end)
        if ok and clipID and format and format(row.start) == row.timecode then
            for _, clip in ipairs(timeline:GetItemListInTrack('subtitle', resultTrack) or {}) do
                if clip:GetStart() == row.start and clip:GetUniqueId() == clipID and clip:GetName() == row.text then
                    local current = project:GetCurrentTimeline()
                    if not current or current:GetUniqueId() ~= timelineID then
                        project:SetCurrentTimeline(timeline)
                        current = project:GetCurrentTimeline()
                        if not current or current:GetUniqueId() ~= timelineID then
                            items.Status.Text = 'Resolve 未能打开所选时间线。'
                            return
                        end
                    end
                    timeline:SetCurrentTimecode(row.timecode)
                    local timecode = timeline:GetCurrentTimecode() or ''
                    if timecode:gsub(';', ':') == row.timecode:gsub(';', ':') then
                        items.Status.Text = '已跳转到 ' .. row.timecode
                    else
                        items.Status.Text = 'Resolve 未能跳转到 ' .. row.timecode
                    end
                    return
                end
            end
        end
        invalidate_index()
        clear_results()
        items.Status.Text = '所选字幕已变化，请重新检索。'
    end

    local closingGeometry
    local function close()
        if closing then return end
        closing = true
        job = nil
        local ok, geometry = pcall(function()
            window.Enabled = false
            return window.Geometry
        end)
        if ok then closingGeometry = geometry end
        dispatcher:ExitLoop()
    end

    window.On[windowID].Close = close
    window.On[windowID].Show = function()
        if job or closing then return end
        invalidate_index()
        local _, timeline = refresh_source()
        clear_results()
        if timeline and #trackNames > 0 then
            local track = items.Track.CurrentIndex + 1
            start_work(function()
                read_subtitles(timeline, track)
                show_search_hint()
            end, '正在读取字幕…', '读取字幕失败，请重试检索。')
        else
            show_search_hint()
        end
    end
    window.On[windowID].FocusOut = invalidate_index
    window.On[windowID].Leave = invalidate_index
    window.On.Close.Clicked = close
    window.On.Search.Clicked = search
    window.On.Previous.Clicked = function()
        if page > 1 then page = page - 1; show_page() end
    end
    window.On.Next.Clicked = function()
        if page * pageSize < #rows then page = page + 1; show_page() end
    end
    window.On.Query.ReturnPressed = search
    window.On.Query.TextChanged = function()
        if resultQuery ~= nil and resultQuery ~= (items.Query.Text or '') then
            clear_results()
            items.Status.Text = '按回车或点击「检索」查看新关键词的结果。'
        end
    end
    window.On.Results.ItemDoubleClicked = go_to_result
    window.On.Go.Clicked = go_to_result
    window.On.Timeline.CurrentIndexChanged = function()
        if not refreshing and not job then
            local _, _, sourceChanged = refresh_source()
            if sourceChanged then show_search_hint() end
        end
    end
    window.On.Track.CurrentIndexChanged = function()
        if not refreshing and not job then
            local track = items.Track.CurrentIndex + 1
            if subtitleIndex and subtitleIndex.track ~= track then invalidate_index() end
            if resultTrack ~= nil and resultTrack ~= track then
                clear_results()
                items.Status.Text = '按回车或点击「检索」查看选中字幕轨。'
            end
        end
    end
    refresh_source()
    local ownerProjectID = projectID
    dispatcher.On.Timeout = function(event)
        if closing then return end
        if event.who == workTimer.ID then
            step_work()
        elseif event.who == hostTimer.ID then
            local ok, currentID = pcall(function()
                if not app:GetProductName() then return false end
                local project = manager:GetCurrentProject()
                return project and project:GetUniqueId()
            end)
            if not ok or currentID == false or (ownerProjectID and currentID ~= ownerProjectID) then
                close()
            else
                ownerProjectID = currentID
            end
        end
    end
    show_search_hint()
    window:Show()
    hostTimer:Start()
    local ok, message = pcall(function() dispatcher:RunLoop() end)
    closing = true
    job = nil
    workTimer:Stop()
    hostTimer:Stop()
    dispatcher.On.Timeout = nil
    window:Hide()
    if closingGeometry then
        local saved, errorMessage = pcall(save_window_position, prefsDir, positionPath, closingGeometry)
        if not saved then print('DaFenQi 未能保存窗口位置：' .. tostring(errorMessage)) end
    end
    if not ok then error(message, 0) end
end

local ok, message = pcall(main)
if arrowPath then os.remove(arrowPath) end
if not ok then print('DaFenQi 字幕检索：' .. tostring(message)) end
