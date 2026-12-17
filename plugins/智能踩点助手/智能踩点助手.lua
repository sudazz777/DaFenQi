-- DaFenQi Plugin Version: 1.2.1
local title = '智能踩点助手'
local app = rawget(_G, 'resolve') or bmd.scriptapp('Resolve')
local manager = assert(app:GetProjectManager(), '无法连接达芬奇。')
local fusion = app:Fusion()
local ui = assert(fusion.UIManager, '需要 DaVinci Resolve Studio 的脚本界面。')
local windowID = 'DaFenQiBeatAssistant'
for _, existing in ipairs(ui:FindWindows(windowID) or {}) do
    if existing.Visible then existing:Raise(); return end
end

local directory = assert(os.getenv('HOME')) .. '/Library/Application Support/DaFenQi/BeatAssistant/'
local tools = dofile(directory .. 'beat_tools.lua')
local engine = directory .. 'ibt'
local dispatcher = bmd.UIDispatcher(ui)
local theme = [[
    QWidget {background:#1b1e24;color:#e6e9ef;font-size:13px;}
    QLabel {background:transparent;}
    QPushButton {background:#303746;border:1px solid #475064;border-radius:5px;
        padding:6px 8px;min-height:20px;}
    QPushButton:hover {border-color:#78a4c9;}
    QPushButton:checked {background:#644e91;border-color:#a590ce;color:white;font-weight:600;}
    QPushButton:disabled {color:#747e8e;background:#262b35;border-color:#353c4a;}
    QCheckBox {spacing:8px;}
]]
local primary = [[QPushButton {background:#644e91;border:1px solid #9077bf;
    border-radius:5px;color:white;font-weight:600;}
    QPushButton:hover {background:#745ca3;}
    QPushButton:disabled {background:#262b35;color:#747e8e;border-color:#353c4a;}]]

local function details()
    local project = manager:GetCurrentProject()
    local timeline = project and project:GetCurrentTimeline()
    return project, timeline
end

local function context_line()
    local project, timeline = details()
    return '工程  ' .. (project and project:GetName() or '—') .. '     ·     时间线  '
        .. (timeline and timeline:GetName() or '—')
end

-- Reserve the footer before the first show so macOS does not resize the window while painting it.
local windowHeight = 442
local window = dispatcher:AddWindow({
    ID = windowID, WindowTitle = title, Geometry = {160, 160, 570, windowHeight},
    MinimumSize = {540, windowHeight}, StyleSheet = theme,
    WindowFlags = {Tool = true, WindowTitleHint = true, WindowCloseButtonHint = true},
    Events = {Close = true},
}, ui:VGroup{Spacing = 10,
    ui:Label{Text = title, StyleSheet = 'font-size:23px;font-weight:700;', Weight = 0},
    ui:Label{ID = 'Context', Text = context_line(), TextFormat = 'PlainText',
        StyleSheet = 'color:#abb4c5;', WordWrap = true, Weight = 0},
    ui:Label{ID = 'Source', Text = '请在时间线选中一段音乐。', TextFormat = 'PlainText',
        StyleSheet = 'color:#abb4c5;', WordWrap = true, Weight = 0},
    ui:HGroup{Spacing = 8, Weight = 0,
        ui:Button{ID = 'DetectTimeline', Text = '识别时间线', StyleSheet = primary, Weight = 1},
        ui:Button{ID = 'Drum', Text = '设播放头为鼓点', Checkable = true, Weight = 0},
    },
    ui:HGroup{Spacing = 6, Weight = 0,
        ui:Button{ID = 'AllBeats', Text = '全部拍点', Checkable = true, Weight = 1},
        ui:Button{ID = 'OddBeats', Text = '拍子Ⅰ', Checkable = true, Weight = 1},
        ui:Button{ID = 'EvenBeats', Text = '拍子Ⅱ', Checkable = true, Weight = 1},
        ui:Button{ID = 'ClickAudio', Text = '拍子音频', Checkable = true, Weight = 1},
    },
    ui:HGroup{Spacing = 6, Weight = 0,
        ui:Label{Text = 'BPM', Weight = 0},
        ui:LineEdit{ID = 'Tempo', PlaceholderText = '自动', Weight = 1,
            StyleSheet = 'background:#242c39;border:1px solid #475064;border-radius:4px;padding:6px;'},
        ui:Label{ID = 'Anchor', Text = '未定位', Weight = 1},
    },
    ui:HGroup{Spacing = 12, Weight = 0,
        ui:CheckBox{ID = 'Regular', Text = '假定拍子无变化', Checked = true, Weight = 1},
        ui:CheckBox{ID = 'Sync', Text = '同步同一音乐的所有片段', Checked = true, Weight = 1},
    },
    ui:Label{ID = 'Stats', Text = 'BPM —     ·     拍点 —',
        StyleSheet = 'color:#a5d4ef;font-size:14px;font-weight:600;', Weight = 0},
    ui:VGap{0, 1},
    ui:Button{ID = 'Create', Text = '创建标记', StyleSheet = primary, Enabled = false, Weight = 0},
    ui:Label{ID = 'Status', Text = '选中时间线上的音乐后，点击「识别时间线」。', TextFormat = 'PlainText',
        StyleSheet = 'background:#242c39;border:1px solid #3b4659;border-radius:6px;padding:8px;',
        MinimumSize = {0, 40}, WordWrap = true, Weight = 0},
})
window:SetAttribute('WA_QuitOnClose', false)
local items = window:GetItems()
local modeButtons = {'AllBeats', 'OddBeats', 'EvenBeats', 'ClickAudio'}
local selectedMode = 1
local source, beats, regular, bpm, target, anchor
local busy = false

local function clip_range(clip, fps)
    local speed = clip:GetSpeed() or {}
    local left = tonumber(clip:GetLeftOffset(true))
    local duration = tonumber(clip:GetDuration(true))
    local first = tonumber(clip:GetSourceStartTime())
    local last = tonumber(clip:GetSourceEndTime())
    local percentage = tonumber(speed.Percentage)
    assert(percentage and math.abs(percentage - 100) < 0.0001 and not speed.Reverse
        and not speed.ReverseSpeed and left and duration and duration > 0 and first and last
        and math.abs(first * fps - left) <= 0.51
        and math.abs((last - first) * fps - duration) <= 0.51,
        '音乐片段存在变速或帧映射异常。请选择原速正向播放的音乐。')
    local right = tonumber(clip:GetRightOffset(true))
    assert(right and right >= 0, '无法确认音乐可延长的范围。')
    return left + duration + right, first, last
end

local function audible_beats(list, relative)
    local audible = {}
    for _, beat in ipairs(list) do
        if beat >= target.first and beat < target.last then
            audible[#audible + 1] = relative and beat - target.first or beat
        end
    end
    return audible
end

local function drum_tempo()
    local text = items.Tempo.Text:match('^%s*(.-)%s*$')
    if text == '' then return bpm end
    local value = tonumber(text)
    assert(value and value > 0 and value % 1 == 0, '请输入正整数 BPM，或留空使用自动值。')
    return value
end

local function update()
    items.DetectTimeline.Enabled = not busy
    items.Create.Enabled = not busy and beats ~= nil
    for index, id in ipairs(modeButtons) do
        items[id].Enabled = not busy
        items[id].Checked = selectedMode == index - 1
    end
    local drum = selectedMode == 4
    items.Drum.Enabled = not busy and target ~= nil
    items.Drum.Checked = drum
    items.Tempo.Enabled = not busy and drum
    items.Anchor.Text = drum and ('鼓点  ' .. anchor.timecode) or '鼓点未定位'
    items.Sync.Enabled = not busy and selectedMode ~= 3
    items.Regular.Enabled = not busy and not drum
    items.Create.Text = selectedMode == 3 and '导出拍子音频' or '创建标记'
    local list = items.Regular.Checked and regular or beats
    if drum then
        items.Stats.Text = string.format('自动 BPM %d     ·     鼓点向前后延伸，留空使用自动值', bpm)
    elseif bpm then
        items.Stats.Text = string.format('BPM %d     ·     整首 %d 拍', bpm, #list)
            .. string.format('     ·     识别选段 %d 拍', #audible_beats(list))
    else
        items.Stats.Text = 'BPM —     ·     拍点 —'
    end
end

local function matching_clip()
    local project, timeline = details()
    assert(timeline and target and project:GetUniqueId() == target.project
        and timeline:GetUniqueId() == target.timeline, '当前工程或时间线已切换，请重新识别音乐。')
    local fps = tonumber(timeline:GetSetting('timelineFrameRate'))
    assert(fps and fps > 0, '无法确认时间线帧率。')
    for track = 1, timeline:GetTrackCount('audio') do
        for _, clip in ipairs(timeline:GetItemListInTrack('audio', track) or {}) do
            if clip:GetUniqueId() == target.clip then
                assert(not timeline:GetIsTrackLocked('audio', track), '请先解锁音乐所在音轨。')
                local media = clip:GetMediaPoolItem()
                assert(media and media:GetClipProperty('File Path') == source, '音乐已更换，请重新识别。')
                local frames, first = clip_range(clip, fps)
                return clip, fps, frames, first, timeline
            end
        end
    end
    error('找不到已识别的片段，请重新选中音乐并识别。')
end

local function write_clip(clip, marks)
    local existing = assert(clip:GetMarkers(), '无法读取已有标记。')
    local added, skipped, failed = 0, 0, 0
    local written = {}
    for _, mark in ipairs(marks) do
        if existing[mark.frame] then
            skipped = skipped + 1
        elseif clip:AddMarker(mark.frame, mark.color, '拍点 ' .. mark.index, title, 1, 'DaFenQi.IBT') then
            written[#written + 1] = mark
        else
            failed = failed + 1
        end
    end
    local actual = clip:GetMarkers() or {}
    for _, mark in ipairs(written) do
        if actual[mark.frame] and actual[mark.frame].customData == 'DaFenQi.IBT' then
            added = added + 1
        else
            failed = failed + 1
        end
    end
    return added, skipped, failed
end

local function write_markers(list, mode)
    local clip, fps, frames, _, timeline = matching_clip()
    if mode == 4 then
        assert(anchor and anchor.fps == fps, '请重新定位鼓点。')
        list = tools.drum_beats(anchor.frame, fps, frames, drum_tempo())
        mode = 0
    end
    -- TimelineItem markers use source frames, including trimmed handles.
    local marks = tools.plan(list, fps, frames, mode)
    local clips, excluded = {clip}, 0
    if items.Sync.Checked then
        for track = 1, timeline:GetTrackCount('audio') do
            local locked = timeline:GetIsTrackLocked('audio', track)
            for _, other in ipairs(timeline:GetItemListInTrack('audio', track) or {}) do
                if other:GetUniqueId() ~= target.clip then
                    local media = other:GetMediaPoolItem()
                    if media and media:GetClipProperty('File Path') == source then
                        local ok, length = pcall(clip_range, other, fps)
                        if not locked and ok and math.abs(length - frames) <= 0.51 then
                            clips[#clips + 1] = other
                        else
                            excluded = excluded + 1
                        end
                    end
                end
            end
        end
    end
    local added, skipped, failed = 0, 0, 0
    for _, item in ipairs(clips) do
        local a, b, c = write_clip(item, marks)
        added, skipped, failed = added + a, skipped + b, failed + c
    end
    items.Context.Text = context_line()
    return string.format('%d 段音乐，新增 %d 个，已有 %d 个，失败 %d 个。', #clips, added, skipped, failed)
        .. (excluded > 0 and string.format('跳过锁定或不兼容片段 %d 段。', excluded) or '')
end

function window.On.Drum.Clicked()
    if busy or not target then return end
    local ok, result = pcall(function()
        local clip, fps, _, first, timeline = matching_clip()
        local position, tc = tools.playhead(timeline, fps)
        local offset = position - clip:GetStart(true)
        assert(offset >= 0 and offset < clip:GetDuration(true),
            '请把播放头放在已识别音乐片段的鼓点上。')
        return {frame = math.floor(first * fps + offset + 0.5), timecode = tc, fps = fps}
    end)
    if ok then
        anchor, selectedMode = result, 4
        items.Status.Text = '已定位鼓点。可修改 BPM，再点「创建标记」。重新定位请再点鼓点按钮。'
    else
        if selectedMode == 4 then selectedMode = 1 end
        anchor = nil
        items.Status.Text = tostring(result)
    end
    update()
end

local function reset_source()
    source, beats, regular, bpm, target, anchor = nil, nil, nil, nil, nil, nil
    if selectedMode == 4 then selectedMode = 1 end
    items.Tempo.Text = ''
    items.Tempo.PlaceholderText = '自动'
end

local function detect(picked, selected, display)
    busy = true
    reset_source()
    items.Context.Text = context_line()
    items.Source.Text = display
    items.Status.Text = '正在检测音乐节拍…'
    update()
    local ok, detected = pcall(tools.detect, engine, picked)
    if ok then
        source, beats, target = picked, detected, selected
        bpm, regular = tools.grid(beats)
        items.Tempo.PlaceholderText = string.format('自动 %d', bpm)
        items.Status.Text = '检测完成。选择拍点类型，或把播放头对准鼓点后点击「设播放头为鼓点」。'
    else
        items.Status.Text = tostring(detected)
    end
    busy = false
    update()
end

function window.On.DetectTimeline.Clicked()
    if busy then return end
    local ok, path, selected, display = pcall(function()
        local project, timeline = details()
        assert(timeline, '请先打开要处理的时间线。')
        local audio, track
        for _, item in ipairs(timeline:GetSelectedClips() or {}) do
            local identity = item:GetTrackTypeAndIndex()
            if identity and identity[1] == 'audio' then
                assert(not audio, '请在时间线上只选中一段音乐。')
                audio, track = item, identity[2]
            end
        end
        assert(audio, '请先在时间线上选中一段音乐。')
        assert(not timeline:GetIsTrackLocked('audio', track), '请先解锁选中音乐的音轨。')
        local media = audio:GetMediaPoolItem()
        local file = media and media:GetClipProperty('File Path')
        assert(type(file) == 'string' and file ~= '', '选中的片段没有可读取的本地音频文件。')
        local fps = tonumber(timeline:GetSetting('timelineFrameRate'))
        assert(fps and fps > 0, '无法确认时间线帧率。')
        local _, first, last = clip_range(audio, fps)
        return file, {project = project:GetUniqueId(), timeline = timeline:GetUniqueId(),
            clip = audio:GetUniqueId(), first = first, last = last},
            string.format('A%d  ·  %s', track, audio:GetName())
    end)
    if not ok then
        reset_source()
        items.Source.Text = '请在时间线选中一段音乐。'
        items.Status.Text = tostring(path)
        update()
        return
    end
    detect(path, selected, display)
end

function window.On.Create.Clicked()
    if busy or not beats then return end
    local mode = selectedMode
    local list = items.Regular.Checked and regular or beats
    busy = true
    update()
    local ok, message = pcall(function()
        if mode == 3 then
            local audible = audible_beats(list, true)
            assert(#audible > 0, '选中范围内没有可导出的拍点。')
            local folder = fusion:RequestDir(source:match('^(.*)/[^/]+$'))
            if type(folder) ~= 'string' or folder == '' then return '已取消导出。' end
            local name = source:match('[^/]+$'):gsub('%.[^.]+$', '')
            local base = folder:gsub('/+$', '') .. '/' .. name .. '_拍子'
            local output, suffix = base .. '.wav', 2
            local existing = io.open(output, 'rb')
            while existing do
                existing:close()
                output = base .. ' ' .. suffix .. '.wav'
                suffix = suffix + 1
                existing = io.open(output, 'rb')
            end
            tools.write_clicks(output, audible)
            return '已保存拍子音频。将它与识别时片段的开头对齐即可。'
        end
        return write_markers(list, mode)
    end)
    items.Status.Text = ok and message or tostring(message)
    busy = false
    update()
end

for index, id in ipairs(modeButtons) do
    local mode = index - 1
    window.On[id].Clicked = function()
        selectedMode = mode
        update()
    end
end
window.On.Regular.Toggled = update
window.On[windowID].Close = function() dispatcher:ExitLoop() end
update()
window:Show()
dispatcher:RunLoop()
window:Hide()
