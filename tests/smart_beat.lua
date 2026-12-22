-- From the repository root: python3 tools/run_lua.py tests/smart_beat.lua <LuaJIT library>
local root = 'plugins/智能踩点助手/'
local tools = dofile(root .. 'beat_tools.lua')
local function value(v) return function() return v end end

assert(tools.tempo({0,60/99.39,120/99.39,180/99.39}) == 99)
assert(tools.tempo({0,60/99.6,120/99.6}) == 100)
local tc = {GetStartTimecode=value('00:00:59;29'), GetStartFrame=value(1799),
    GetCurrentTimecode=value('00:01:00;02'), GetSetting=value('1')}
assert(tools.playhead(tc, 29.97) == 1800)
tc.GetStartTimecode, tc.GetCurrentTimecode = value('23:59:59:24'), value('00:00:00:00')
tc.GetSetting = value('0')
assert(tools.playhead(tc, 25) == 1800)

local aligned = tools.align({0,2.02,4,8}, {1,5,9,17}, 2.1, 120)
assert(#aligned == 4 and aligned[2] == 2.1 and aligned[4] == 8.1)
assert(#tools.plan({0, 0.01, 1, 2}, 25, 50) == 2)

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
tools.detect = value({times={0,2,4,6,8,10},indices={1,5,9,13,17,21},bpm=120})
local launch = assert(loadfile(root .. '智能踩点助手.lua'))
setfenv(launch, setmetatable({dofile=value(tools)}, {__index=_G}))
launch()
assert(not items.Choose and not items.Drum.Enabled)
events.DetectTimeline.Clicked()
assert(not items.OddBeats and not items.EvenBeats and not items.AllBeats)
assert(not items.Downbeats and not items.ClickAudio and not tools.write_clicks)
assert(items.Regular.Checked and items.Drum.Enabled and items.Create.Enabled)
assert(items.Stats.Text:find("整首 12 个重拍"))
events.Create.Clicked()
assert(existing[0] and existing[250] and not existing[13] and existing[150].customData=='manual')
existing = {}
events.Drum.Clicked()
assert(items.Drum.Checked and items.Tempo.Enabled)
tl.GetCurrentTimecode = value('01:00:07:00')
events.Create.Clicked()
assert(existing[0] and existing[100] and existing[150] and not existing[163] and existing[250])
events.Create.Clicked()
assert(items.Status.Text:find('已有 12 个'))
existing = {}
items.Tempo.Text='99.39'
events.Create.Clicked()
assert(not next(existing) and items.Status.Text:find('BPM'))
items.Tempo.Text=' 60.0 '
events.Create.Clicked()
assert(existing[50] and existing[150] and existing[250] and not existing[163])
existing = {}
tl.GetIsTrackLocked=value(true)
events.Create.Clicked()
assert(not next(existing) and items.Status.Text:find('解锁'))
tl.GetIsTrackLocked=value(false)
tl.GetCurrentTimecode=value('01:00:08:00')
events.Drum.Clicked()
assert(not items.Drum.Checked and items.Status.Text:find('自动定位'))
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
assert(not copyMarks[50])
items.Sync.Checked=true
tl.GetIsTrackLocked=function(_,kind,n) return n==2 end
events.Create.Clicked()
assert(not copyMarks[50])
tl.GetIsTrackLocked=value(false)
events.Create.Clicked()
assert(copyMarks[50] and copyMarks[150].customData=='manual')
tl.GetCurrentTimecode=value('01:00:06:00')
events.Drum.Clicked()
items.Tempo.Text='99'
events.Create.Clicked()
assert(copyMarks[211] and existing[211] and copyMarks[150].customData=='manual')

-- Irregular 4/4: extra hits inside a bar and a missed bar.
local points = {0,2,2.5,4,8,10,12,14,16,18,20,22}
local fit = tools.fit_bars(points,120)
assert(fit.meter==4 and fit.bpm==120)
local steady=tools.steady_grid(fit,24)
assert(#steady==12 and math.abs(steady[4]-6)<1e-8 and math.abs(steady[3]-4)<1e-8)
local anchored=tools.steady_grid(fit,24,5.25,100)
assert(anchored[3]==5.25 and math.abs(anchored[4]-7.65)<1e-6)
assert(tools.fit_bars({0,2},120)==nil)
assert(tools.fit_bars({0,1.5,3,4.5,6},120).meter==3)
local long=tools.plan(tools.steady_grid({period=5/3,origin=0.22,meter=4},177),25,4425)
assert(#long==107 and long[1].frame==6)
for i=2,#long do
    local gap=long[i].frame-long[i-1].frame
    assert(gap==41 or gap==42)
end
tools.detect=value({times=points,indices={1,5,6,9,17,21,25,29,33,37,41,45},bpm=120})
items.Sync.Checked=false
events.DetectTimeline.Clicked()
existing={}
items.Regular.Checked=false
events.Regular.Toggled()
events.Create.Clicked()
assert(existing[63] and not existing[150])
existing={}
items.Regular.Checked=true
events.Regular.Toggled()
events.Create.Clicked()
assert(not existing[63] and existing[150])

-- A compound reuses a trimmed source and contains a crossfade without media.
local original = clip.GetMediaPoolItem
local function part(at,left,length)
    return {GetClipEnabled=value(true),GetMediaPoolItem=original,
        GetStart=value(at),GetLeftOffset=value(left),GetDuration=value(length),GetSpeed=clip.GetSpeed}
end
local edit1, edit2 = part(90000,100,300), part(90300,200,300)
local transition = {GetClipEnabled=value(true),GetMediaPoolItem=value(nil),GetSourceStartFrame=value(nil)}
local compound = {GetStartFrame=value(90000),GetEndFrame=value(90600),GetUniqueId=value('compound'),
    GetTrackCount=value(1), GetIsTrackEnabled=value(true),GetItemListInTrack=value({edit1,transition,edit2})}
clip.GetCompoundClip=value(compound)
clip.GetMediaPoolItem=value({GetClipProperty=function(_,k) return k=='FPS' and 25 or '' end})
local path,key,edits=tools.music_source(clip,25)
assert(path=='/test.wav' and key and #edits==2)
local mapped, flags=tools.remap({0,4,8,12,16,20},{false,true,false,true,false,true},edits,25)
assert(table.concat(mapped,',')=='0,4,8,12,16,20' and flags[1] and not flags[4] and flags[5])
tools.detect=function(_,file,parts,fps)
    assert(file==path and #parts==2 and fps==25)
    return {times={0,2,4,6,8,10},indices={1,5,9,13,17,21},bpm=120}
end
events.DetectTimeline.Clicked()
assert(items.Create.Enabled and items.Source.Text:find('复合音乐') and items.Status.MinimumSize[2]>=72)
existing={}
edit2.GetLeftOffset=value(250)
events.Create.Clicked()
assert(not next(existing) and items.Status.Text:find('剪口') and not items.Status.Text:find('%.lua:'))
edit2.GetMediaPoolItem=value({GetClipProperty=value('/second.wav')})
events.DetectTimeline.Clicked()
assert(not items.Create.Enabled and items.Status.Text:find('多首音乐') and not items.Status.Text:find('%.lua:'))
clip.GetCompoundClip=value(nil)
events.DetectTimeline.Clicked()
assert(items.Status.Text:find('源文件') and not items.Status.Text:find('%.lua:'))
