-- From the repository root: python3 tools/run_lua.py tests/smart_beat.lua <LuaJIT library>
local root = 'plugins/智能踩点助手/'
local tools = dofile(root .. 'beat_tools.lua')
local function value(v) return function() return v end end

local rounded, regular = tools.grid({0,60/99.39,120/99.39,180/99.39})
assert(rounded == 99 and math.abs(regular[2]-regular[1]-60/99) < 1e-9)
assert(tools.grid({0,60/99.6,120/99.6}) == 100)
local tc = {GetStartTimecode=value('00:00:59;29'), GetStartFrame=value(1799),
    GetCurrentTimecode=value('00:01:00;02'), GetSetting=value('1')}
assert(tools.playhead(tc, 29.97) == 1800)
tc.GetStartTimecode, tc.GetCurrentTimecode = value('23:59:59:24'), value('00:00:00:00')
tc.GetSetting = value('0')
assert(tools.playhead(tc, 25) == 1800)

local bpm, fps, anchor = 99.4, 25, 2097
local grid = tools.drum_beats(anchor, fps, 90000, bpm)
local marks = tools.plan(grid, fps, 90000, 0)
local before = math.floor(anchor * bpm / (fps * 60))
assert(#marks > 5900 and marks[before+1].frame == anchor)
for i, mark in ipairs(marks) do
    local expected = anchor + (i - before - 1) * fps * 60 / bpm
    assert(math.abs(mark.frame - expected) <= 0.500001)
end
assert(not pcall(tools.drum_beats, 0, 25, 100, 0))
assert(not pcall(tools.drum_beats, 0, 25, 100, -10))
assert(#tools.plan({0, 0.01, 1, 2}, 25, 50, 0) == 2)

-- Exercise the real window handlers without a project or filesystem writes.
local items, events = {}, {}
local ui = setmetatable({FindWindows=value({})}, {__index=function()
    return function(_, spec)
        if spec.ID then items[spec.ID], events[spec.ID] = spec, {} end
        return spec
    end
end})
local win = {On=events, GetItems=value(items), SetAttribute=value(), Show=value(), Hide=value()}
local dispatch = {AddWindow=function(_, props) events[props.ID]={}; return win end, RunLoop=value()}
bmd = {UIDispatcher=value(dispatch)}
local existing = {[150]={customData='manual'}}
local clip = {GetTrackTypeAndIndex=value({'audio',1}), GetName=value('music'),
    GetUniqueId=value('clip'), GetMediaPoolItem=value({GetClipProperty=value('/test.wav')}),
    GetStart=value(90100), GetDuration=value(100), GetSpeed=value({Percentage=100}),
    GetLeftOffset=value(100), GetRightOffset=value(400), GetSourceStartTime=value(4),
    GetSourceEndTime=value(8), GetMarkers=function() return existing end,
    AddMarker=function(_, frame, color, name, note, duration, data)
        assert(frame >= 0 and frame < 600 and not existing[frame])
        existing[frame] = {customData=data}
        return true
    end}
local tl = {GetSelectedClips=value({clip}), GetSetting=function(_, k)
    return k=='timelineFrameRate' and '25' or '0' end,
    GetStartTimecode=value('01:00:00:00'), GetStartFrame=value(90000),
    GetCurrentTimecode=value('01:00:06:00'), GetTrackCount=value(1), GetIsTrackLocked=value(false),
    GetItemListInTrack=value({{GetUniqueId=value('other'),GetMediaPoolItem=value(nil)},clip}),
    GetName=value('timeline'), GetUniqueId=value('tl')}
local project = {GetCurrentTimeline=value(tl), GetName=value('project'), GetUniqueId=value('project')}
resolve = {GetProjectManager=value({GetCurrentProject=value(project)}), Fusion=value({UIManager=ui})}
tools.detect = value({0,0.5,1,1.5,2,2.5,3,3.5,4,4.5,5,5.5,6,6.5,7,7.5,8,8.5,9,9.5,10})
local launch = assert(loadfile(root .. '智能踩点助手.lua'))
setfenv(launch, setmetatable({dofile=value(tools)}, {__index=_G}))
launch()
assert(not items.Choose and not items.Drum.Enabled)
events.DetectTimeline.Clicked()
assert(items.OddBeats.Checked and items.Drum.Enabled and items.Create.Enabled)
events.Create.Clicked()
assert(existing[0] and existing[250] and not existing[13] and existing[150].customData=='manual')
events.EvenBeats.Clicked()
events.Create.Clicked()
assert(existing[13] and existing[238])
existing = {}
events.Drum.Clicked()
assert(items.Drum.Checked and items.Tempo.Enabled and not items.Regular.Enabled)
tl.GetCurrentTimecode = value('01:00:07:00')
events.Create.Clicked()
assert(existing[0] and existing[138] and existing[150] and existing[163] and existing[588])
events.Create.Clicked()
assert(items.Status.Text:find('已有 48 个'))
existing = {}
items.Tempo.Text='99.39'
events.Create.Clicked()
assert(not next(existing) and items.Status.Text:find('BPM'))
items.Tempo.Text=' 60.0 '
events.Create.Clicked()
assert(existing[125] and existing[150] and existing[175] and not existing[163])
existing = {}
tl.GetIsTrackLocked=value(true)
events.Create.Clicked()
assert(not next(existing) and items.Status.Text:find('解锁'))
tl.GetIsTrackLocked=value(false)
tl.GetCurrentTimecode=value('01:00:08:00')
events.Drum.Clicked()
assert(not items.Drum.Checked and items.Status.Text:find('播放头'))
events.DetectTimeline.Clicked()
assert(items.Tempo.Text=='' and not items.Drum.Checked)
tl.GetUniqueId=value('changed')
events.Create.Clicked()
assert(not next(existing) and items.Status.Text:find('切换'))

tl.GetUniqueId=value('tl')
local copyMarks = {[150]={customData='manual'}}
local copy = setmetatable({GetUniqueId=value('copy'),GetLeftOffset=value(300),
    GetRightOffset=value(200),GetSourceStartTime=value(12),GetSourceEndTime=value(16),
    GetMarkers=function() return copyMarks end,
    AddMarker=function(_,f,color,name,note,duration,data)
        assert(not copyMarks[f])
        copyMarks[f]={customData=data}
        return true
    end}, {__index=clip})
tl.GetTrackCount=value(2)
tl.GetItemListInTrack=function(_,kind,n) return n==1 and {clip} or {copy} end
assert(items.Sync.Checked)
items.Sync.Checked=false
events.Create.Clicked()
assert(not copyMarks[25])
items.Sync.Checked=true
tl.GetIsTrackLocked=function(_,kind,n) return n==2 end
events.Create.Clicked()
assert(not copyMarks[25])
tl.GetIsTrackLocked=value(false)
events.Create.Clicked()
assert(copyMarks[25] and copyMarks[150].customData=='manual')
tl.GetCurrentTimecode=value('01:00:06:00')
events.Drum.Clicked()
items.Tempo.Text='99'
events.Create.Clicked()
assert(copyMarks[165] and existing[165] and copyMarks[150].customData=='manual')
