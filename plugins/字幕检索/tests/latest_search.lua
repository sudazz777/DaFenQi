local function read_file(path)
    local file = assert(io.open(path, 'r'))
    local text = file:read('*a')
    file:close()
    return text
end

local function noop() end
local timers = {}
local ui = setmetatable({}, {__index = function() return noop end})
function ui:Timer(properties)
    local timer = {ID = properties.ID, running = false}
    function timer:Start() self.running = true end
    function timer:Stop() self.running = false end
    timers[properties.ID:match('(Search)$') or properties.ID:match('(Work)$') or 'Host'] = timer
    return timer
end
local items = {Timeline = {CurrentIndex = 0, Clear = noop, AddItem = noop},
    Track = {CurrentIndex = 0, Clear = noop, AddItem = noop}, Query = {Text = '', Enabled = true},
    Search = {Enabled = true}, Status = {Repaint = noop}, Previous = {}, Next = {}, Go = {}}
local displays = {}
local tree = {SetHeaderItem = noop, ColumnWidth = {}}
function tree:Clear() self.visibleRows = {} end
function tree:NewItem() return {Text = {}} end
function tree:AddTopLevelItems(rows)
    self.visibleRows = rows
    displays[#displays + 1] = rows[1].Text[1]
end
items.Results = tree

local window = {On = setmetatable({}, {__index = function(self, id)
    local slot = {}
    rawset(self, id, slot)
    return slot
end}), SetAttribute = noop, Hide = noop}
function window:GetItems() return items end
function window:Show() self.On.DaFenQiSubtitleSearchV2.Show() end

local clips, scans = {}, 0
for i = 1, 600 do
    local line = ({'甲段字幕', '乙段字幕', '丙段字幕'})[i] or '其他字幕'
    clips[i] = {GetName = function() return line end, GetStart = function() return i * 25 end}
end
local timeline = {
    GetUniqueId = function() return 'timeline' end,
    GetName = function() return 'Main' end,
    GetTrackCount = function() return 2 end,
    GetTrackName = function(_, _, track) return tostring(track) end,
    GetSetting = function(_, name) return name == 'timelineFrameRate' and 25 or false end,
    GetStartTimecode = function() return '00:00:00:00' end,
    GetStartFrame = function() return 0 end,
}
function timeline:GetItemListInTrack()
    scans = scans + 1
    return clips
end
local project = {GetUniqueId = function() return 'project' end, GetTimelineCount = function() return 1 end,
    GetTimelineByIndex = function() return timeline end, GetCurrentTimeline = function() return timeline end}
resolve = {GetProjectManager = function() return {GetCurrentProject = function() return project end} end,
    Fusion = function() return {UIManager = ui} end}
local dispatcher = {On = {}, AddWindow = function() return window end, ExitLoop = noop}
bmd = {UIDispatcher = function() return dispatcher end}

local function tick(label)
    local timer = assert(timers[label])
    assert(timer.running)
    timer.running = false
    dispatcher.On.Timeout({who = timer.ID})
end

local function enter(text, submit)
    items.Query.Text = text
    window.On.Query.TextChanged()
    if submit then submit() end
end

local function finish_search()
    tick('Search')
    local steps = 0
    while timers.Work.running do
        tick('Work')
        steps = steps + 1
        assert(steps <= 8, 'search never finished')
    end
end

local completed = false
function dispatcher:RunLoop()
    -- Rapid clicks coalesce, including when the startup prefetch is queued.
    assert(timers.Work.running and items.Query.Enabled and items.Search.Enabled)
    enter('甲段', window.On.Search.Clicked)
    enter('乙段', window.On.Search.Clicked)
    enter('丙段', window.On.Query.ReturnPressed)
    assert(scans == 0 and not timers.Work.running and #displays == 0)
    finish_search()
    assert(scans == 1 and #displays == 1 and displays[1] == '丙段字幕')

    -- A fresh click with the same input cancels the coroutine already in progress.
    window.On.DaFenQiSubtitleSearchV2.FocusOut()
    enter('甲段', window.On.Search.Clicked)
    tick('Search')
    tick('Work')
    assert(scans == 2 and timers.Work.running)
    window.On.Search.Clicked()
    assert(not timers.Work.running and timers.Search.running)
    enter('乙段', window.On.Search.Clicked)
    finish_search()
    assert(#displays == 2 and displays[2] == '乙段字幕')

    -- A changed input or track cannot publish results from the old request.
    enter('甲段', window.On.Search.Clicked)
    enter('丙段')
    assert(not timers.Search.running and not timers.Work.running and #tree.visibleRows == 0)
    window.On.Search.Clicked()
    items.Track.CurrentIndex = 1
    window.On.Track.CurrentIndexChanged()
    assert(not timers.Search.running and #displays == 2)
    completed = true
end

local clock, elapsed = os.clock, 0
os.clock = function() elapsed = elapsed + 0.03; return elapsed end
local helper = read_file('shared/lua/subtitle_support.lua') .. '\n'
    .. 'load_window_position = function(_, geometry) return geometry end\n'
local script = read_file('plugins/字幕检索/字幕检索.lua')
assert(loadstring((script:gsub('%-%- @DAFENQI_SUBTITLE_SUPPORT@\n', function() return helper end))))()
os.clock = clock
assert(completed, 'latest-request regression checks did not complete')
print('PASS latest click wins before and during scanning; query and track changes clear obsolete results')
