-- Execute the button embedded in the shipped template against both Fusion
-- representations. Only the current tool is available to the callback.
local path="plugins/自制特效/effects/文字渐变/文字渐变.setting"
local f=assert(io.open(path,"rb"))
local source=f:read("*a")
f:close()
local literal=assert(source:match('BTNCS_Execute = (".-"),\n'))
local callback=assert(loadstring(assert(loadstring("return "..literal))()))
local ids={"AutoLines","Separation","Warmth","GradientCenter","GradientWidth",
    "TopRed","TopGreen","TopBlue","BottomRed","BottomGreen","BottomBlue"}
local defaults={1,0.5,1,0.385,0.63,1,220/255,188/255,1,1,1}
local width=assert(source:find('Source = "GradientWidth"',1,true))
assert(source:find('Source = "ResetAll", Name = "恢复所有参数"',width,true))
for _,inner in ipairs({false,true}) do
    for _,animated in ipairs({false,true}) do
        local inputs,values,expected={},{},{}
        for i,id in ipairs(ids) do
            local key=inner and id or "Input"..i
            local expr=animated and i==4
            local connected=animated and (i==1 or i==8)
            inputs[i]={
                GetAttrs=function() return {INPS_ID=key} end,
                GetConnectedOutput=function() if connected then return {} end end,
                GetExpression=function() if expr then return "0.42" end end
            }
            values[key]=0.42
            expected[key]=(expr or connected) and 0.42 or defaults[i]
        end
        local mock={
            GetAttrs=function()return {TOOLS_RegID=inner and "Fuse.ApricotInk" or "MacroOperator"} end,
            GetInputList=function()return inputs end,
            SetInput=function(_,key,value)
                assert(expected[key]==value,"Unexpected parameter change: "..key)
                values[key]=value
            end
        }
        setfenv(callback,{tool=mock,pairs=pairs,ipairs=ipairs})
        for _=1,10 do
            callback()
            for k,v in pairs(expected) do assert(values[k]==v,k) end
        end
    end
end
