-- Run from the repository root with tools/run_lua.py and Fusion's LuaJIT.
local controls={}
function FuRegisterClass(id) assert(id=="ApricotInk") end
self={}
function self:AddInput(_,key,opts)
    controls[key]=opts
    return {Value=opts.INP_Default,GetValue=function(s) return s end}
end
function self:AddOutput() return {Set=function(s,_,result) s.result=result end} end
function Pixel() return {} end
dofile("plugins/自制特效/effects/文字渐变/ApricotInk.fuse")
Create()
for n,where in ipairs({"Top","Bottom"}) do
    for i,name in ipairs({"Red","Green","Blue"}) do
        local c=controls[where..name]
        assert(c.INPID_InputControl=="ColorControl" and c.IC_ControlGroup==n and c.IC_ControlID==i-1)
    end
end
assert(controls.Hold.INP_MinAllowed<=-1.5 and controls.WhiteAt.INP_MaxAllowed>=2.5)
local img={Width=13,Height=23}
function img:GetPixel(x,y,p)
    p.A=(y==11 or x==0) and 0 or (x==1 and 0.35 or 1)
end
function img:CopyOf()
    local copy={count=0}
    function copy:SetPixel(x,y,p)
        self.count=self.count+1
        self[13*y+x]={p.R,p.G,p.B,p.A}
    end
    return copy
end
InInk.GetValue=function() return img end
local request={IsPreCalc=function() return false end,IsStampOnly=function() return false end}
local function run(center,width,top,bottom)
    Center.Value=center
    Feather.Value=width
    Hold.Value=center-width/2
    WhiteAt.Value=center+width/2
    Process(request)
    local frame=OutInk.result
    assert(frame.count==12*22)
    for y=0,22 do
        local pos=(10-y%12)/10
        local t
        if width==0 then t=pos<center and 1 or 0
        else t=math.max(0,math.min(1,0.5+(center-pos)/width)) end
        t=t*Warmth.Value
        for x=0,12 do
            local px=frame[13*y+x]
            if y==11 or x==0 then assert(px==nil) else
                local a=x==1 and 0.35 or 1
                assert(px[4]==a)
                for i=1,3 do
                    assert(math.abs(px[i]-a*(top[i]*t+bottom[i]*(1-t)))<1e-7)
                end
            end
        end
    end
    return frame[13*22+2][1]-frame[2][1]
end
run(0.385,0.63,{1,220/255,188/255},{1,1,1})
Direct.Value=1
TopR.Value,TopG.Value,TopB.Value=1,0.1,0.3
BottomR.Value,BottomG.Value,BottomB.Value=0,0.75,0.9
local a,b={1,0.1,0.3},{0,0.75,0.9}
for _,w in ipairs({0,0.63,1,2,3}) do
    for _,center in ipairs({0,0.385,0.5,1}) do
        local delta=run(center,w,a,b)
        if center==0.5 and w>=1 then
            print("width",w,"red contrast",delta)
            assert(math.abs(delta-1/w)<1e-7)
        end
    end
end
Warmth.Value=0
run(0.5,1,a,b)
Warmth.Value=0.4
run(0.3,2,a,b)
TopR.Value,TopG.Value,TopB.Value=0,0.75,0.9
run(0.5,0.63,b,b)

-- No pixel reads during either metadata-only request.
function img:GetPixel() error("unexpected image access") end
for _,flag in ipairs({"IsStampOnly","IsPreCalc"}) do
    local r=setmetatable({[flag]=function() return true end},{__index=request})
    OutInk.result=nil
    Process(r)
    assert(OutInk.result==img)
end
