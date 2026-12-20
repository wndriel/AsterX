--[[
    ASTERX | BOUNDARY EDITION — v4.6 (KNIFE + PERSIST + SMOOTH)
    v2: correção do voo, checkbox Auto Reset.
    v3: Auto Knife Farm, persistência em disco, fontes abstratas, rename ASTERX.
    v4: background procedural animado, cache de bag label, GUI em chunks.
    v4.1: Kill Competition (preserva último alvo).
    v4.2: kill polling, English UI.
    v4.3: model-based tracking, check de count dentro do tryAttackKnife.
    v4.4: throttle de inRound() e getAliveCount().
    v4.5: counter per-attack, last-alive via attackedRecently (HP-independent).
    v4.6: hot-path optimizations — duration-based tween wait (no 40Hz polling),
          pickCoin sem pcall/FindFirstChild, readBagFromUI com text cache,
          syncCharacterToFloat com pcall pré-definido, background tweens mais
          lentos (60s/20s), pre-warm de inRound no load.
]]

--// Cleanup
local function getEnv()
    if type(getgenv) == "function" then
        local ok, env = pcall(getgenv)
        if ok and type(env) == "table" then return env end
    end
    return _G
end
local ENV = getEnv()
for _, key in ipairs({"ASTERX", "VOID_HUB"}) do
    if type(ENV[key]) == "table" and type(ENV[key].stop) == "function" then
        pcall(ENV[key].stop)
    end
end
for _, k in ipairs({"_ASTERX_GUI", "_ASTERX_TOAST", "_VOID_HUB_GUI", "_VOID_HUB_TOAST"}) do
    local old = ENV[k]
    if old then pcall(function() old:Destroy() end) end
    ENV[k] = nil
end

--// Services
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local VirtualUser = game:GetService("VirtualUser")
local HttpService = game:GetService("HttpService")

local LocalPlayer = Players.LocalPlayer
while not LocalPlayer do task.wait(0.1); LocalPlayer = Players.LocalPlayer end
local PlayerGui = LocalPlayer:WaitForChild("PlayerGui")

--// Disk persistence
local CONFIG_FILE = "asterx_config.json"
local STATS_FILE  = "asterx_stats.json"
local LEGACY_CONFIG_FILE = "voidhub_config.json"
local LEGACY_STATS_FILE  = "voidhub_stats.json"

local function hasFileIO()
    return type(writefile) == "function"
        and type(readfile) == "function"
        and type(isfile) == "function"
end

local function readJson(path)
    if not hasFileIO() then return nil end
    local ok, exists = pcall(isfile, path)
    if not ok or not exists then return nil end
    local ok2, content = pcall(readfile, path)
    if not ok2 or type(content) ~= "string" or content == "" then return nil end
    local ok3, data = pcall(function() return HttpService:JSONDecode(content) end)
    if not ok3 or type(data) ~= "table" then return nil end
    return data
end

local function writeJson(path, data)
    if not hasFileIO() then return false end
    local ok, content = pcall(function() return HttpService:JSONEncode(data) end)
    if not ok or type(content) ~= "string" then return false end
    return pcall(writefile, path, content)
end

local function readJsonWithFallback(newPath, legacyPath)
    local data = readJson(newPath)
    if data then return data end
    return readJson(legacyPath)
end

--// Config
local DEFAULTS = {
    BASE_SPEED   = 28,
    SPEED_VAR    = 0.15,
    TOUCH_RADIUS = 7.8,
    JITTER       = 1.8,
    LIFT         = -3.8,
    MAX_TP_DIST  = 280,
    POST_DELAY   = 0.18,
    LOOP_DELAY   = 0.05,
    MAX_COINS    = 40,
    AUTO_RESET   = true,
    ANTI_AFK     = true,
    KEYBIND      = Enum.KeyCode.Insert,
    KNIFE_ENABLED        = false,
    KNIFE_COOLDOWN       = 0.85,
    KNIFE_RANGE          = 14,
    KNIFE_APPROACH_SPEED = 60,
    KNIFE_TARGET_RADIUS  = 35,
    KILL_GRACE           = 5.0,
    SCAN_THROTTLE        = 0.3,
    USE_KILLS_LEADERSTAT = true,
}

local CONFIG = {}
for k, v in pairs(DEFAULTS) do CONFIG[k] = v end

do
    local configVersion = 1
    local loadedFromFile = false
    local fileCfg = readJsonWithFallback(CONFIG_FILE, LEGACY_CONFIG_FILE)
    if fileCfg then
        for k, v in pairs(fileCfg) do
            if DEFAULTS[k] ~= nil and type(v) == type(DEFAULTS[k]) then
                CONFIG[k] = v
            end
        end
        -- Migrate the old 52-stud initial setting once, while preserving later choices.
        if (tonumber(fileCfg._version) or 0) < configVersion
            and tonumber(fileCfg.BASE_SPEED) == 52 then
            CONFIG.BASE_SPEED = DEFAULTS.BASE_SPEED
        end
        loadedFromFile = true
    end
    if not loadedFromFile and type(ENV.VOID_HUB_CONFIG) == "table" then
        for k, v in pairs(ENV.VOID_HUB_CONFIG) do
            if DEFAULTS[k] ~= nil and type(v) == type(DEFAULTS[k]) then
                CONFIG[k] = v
            end
        end
        if tonumber(ENV.VOID_HUB_CONFIG.BASE_SPEED) == 52 then
            CONFIG.BASE_SPEED = DEFAULTS.BASE_SPEED
        end
    end
end

local state = {
    running = false, busy = false, status = "Idle",
    bag = 0, localBag = 0, hasBagUI = false,
    floatPart = nil, floatSync = nil, floatActive = false,
    activeTween = nil, cooldown = {}, currentContainer = nil,
    lastReset = 0,
    stats = { coins = 0, resets = 0, knifeHits = 0 },
}

--// Stats persistence
local statsDirty = false
local function markStatsDirty() statsDirty = true end

local function loadStats()
    local data = readJsonWithFallback(STATS_FILE, LEGACY_STATS_FILE)
    if not data then return end
    state.stats.coins     = tonumber(data.coins)     or state.stats.coins
    state.stats.resets    = tonumber(data.resets)    or state.stats.resets
    state.stats.knifeHits = tonumber(data.knifeHits) or state.stats.knifeHits
end

local function saveStats()
    local ok = writeJson(STATS_FILE, {
        coins     = state.stats.coins     or 0,
        resets    = state.stats.resets    or 0,
        knifeHits = state.stats.knifeHits or 0,
    })
    if ok then statsDirty = false end
    return ok
end

loadStats()

local function getChar() return LocalPlayer.Character end
local function getRoot()
    local c = LocalPlayer.Character
    return c and (c:FindFirstChild("HumanoidRootPart") or c:FindFirstChild("Torso"))
end
local function getHumanoid()
    local c = LocalPlayer.Character
    return c and c:FindFirstChildOfClass("Humanoid")
end

--// Kills leaderstat detection (optional sync)
local killsStat = nil
local startingKills = 0

local function findKillsStat()
    local stats = LocalPlayer:FindFirstChild("leaderstats")
    if not stats then return nil end
    for _, v in ipairs(stats:GetChildren()) do
        if v:IsA("IntValue") then
            local n = string.lower(v.Name)
            if n:find("kill") or n:find("elim") then
                return v
            end
        end
    end
    return nil
end

local function setupKillsStat()
    killsStat = findKillsStat()
    if killsStat then
        startingKills = killsStat.Value
    end
end

setupKillsStat()
LocalPlayer.CharacterAdded:Connect(function()
    task.wait(1.0)
    setupKillsStat()
end)

local function getKillsDisplay()
    if CONFIG.USE_KILLS_LEADERSTAT and killsStat and killsStat.Parent then
        local delta = killsStat.Value - startingKills
        if delta > state.stats.knifeHits then
            state.stats.knifeHits = delta
        end
        return math.max(state.stats.knifeHits, delta)
    end
    return state.stats.knifeHits
end

--// AFK
local afkConn
local function startAfk()
    if afkConn or not CONFIG.ANTI_AFK then return end
    pcall(function()
        afkConn = LocalPlayer.Idled:Connect(function()
            pcall(function()
                VirtualUser:CaptureController()
                VirtualUser:ClickButton2(Vector2.new())
            end)
        end)
    end)
end
local function stopAfk()
    if afkConn then pcall(function() afkConn:Disconnect() end); afkConn = nil end
end

--// Coins
local function isLiveCoin(o)
    return o and o.Parent
        and o.Name == "Coin_Server"
        and o:IsA("BasePart")
        and o:FindFirstChild("TouchInterest") ~= nil
        and o:FindFirstChild("CoinVisual") ~= nil
end

local function getLiveCoins(container)
    local r = {}
    if not container or not container.Parent then return r end
    for _, o in ipairs(container:GetChildren()) do
        if o:IsA("BasePart")
           and o.Name == "Coin_Server"
           and o:FindFirstChild("TouchInterest") ~= nil
           and o:FindFirstChild("CoinVisual") ~= nil then
            r[#r + 1] = o
        end
    end
    return r
end

-- v4.6: cheap child-count pre-check before full filter
local function findActiveMapAndContainer()
    local bestMap, bestContainer, bestCoins = nil, nil, {}
    local bestCount = 0
    for _, m in ipairs(workspace:GetChildren()) do
        if m:IsA("Model") and m.Name ~= "Lobby" then
            local sp = m:FindFirstChild("Spawns")
            local cc = m:FindFirstChild("CoinContainer")
            if sp and cc then
                if #cc:GetChildren() > bestCount then
                    local coins = getLiveCoins(cc)
                    if #coins > bestCount then
                        bestMap, bestContainer, bestCoins = m, cc, coins
                        bestCount = #coins
                    end
                end
            end
        end
    end
    if bestCount == 0 then return nil, nil, {} end
    return bestMap, bestContainer, bestCoins
end

local lastInRoundCheck = 0
local lastInRoundActive = false
local lastInRoundContainer = nil

local function inRound()
    local now = tick()
    if now - lastInRoundCheck < CONFIG.SCAN_THROTTLE then
        if lastInRoundActive then
            if lastInRoundContainer and lastInRoundContainer.Parent then
                return true, lastInRoundContainer
            end
        else
            return false, nil
        end
    end
    local _, cc = findActiveMapAndContainer()
    lastInRoundCheck = now
    lastInRoundActive = cc ~= nil
    lastInRoundContainer = cc
    return lastInRoundActive, cc
end

-- v4.6: no pcall, no FindFirstChild x2, squared distance
local function pickCoin(origin, maxDist, container)
    if not container or not container.Parent then return nil, nil end
    local best, bestD2
    local now = os.clock()
    local maxD2 = maxDist and (maxDist * maxDist) or math.huge
    for _, coin in ipairs(container:GetChildren()) do
        if coin.Parent
           and coin.Name == "Coin_Server"
           and coin:IsA("BasePart")
           and coin:FindFirstChild("TouchInterest") then
            local exp = state.cooldown[coin]
            if not exp or exp <= now then
                local p = coin.Position
                local dx, dy, dz = p.X - origin.X, p.Y - origin.Y, p.Z - origin.Z
                local d2 = dx * dx + dy * dy + dz * dz
                if d2 <= maxD2 and (not bestD2 or d2 < bestD2) then
                    best, bestD2 = coin, d2
                end
            end
        end
    end
    if not best then return nil, nil end
    return best, math.sqrt(bestD2)
end

--// Bag reading with text cache (v4.6: skip regex when text unchanged)
local bagLabel = nil
local lastBagText = nil
local lastBagValue = nil

local function readBagFromUI()
    if bagLabel and bagLabel.Parent then
        local txt = tostring(bagLabel.Text or "")
        if txt == lastBagText then
            return lastBagValue
        end
        lastBagText = txt
        local v = tonumber(txt:match("(%d+)%s*/")) or tonumber(txt:match("^%s*(%d+)%s*$"))
        if v and v >= 0 and v <= CONFIG.MAX_COINS + 10 then
            lastBagValue = v
            return v
        end
        return nil
    end
    local gui = PlayerGui:FindFirstChild("MainGUI")
    if not gui then return nil end
    for _, o in ipairs(gui:GetDescendants()) do
        if o:IsA("TextLabel") or o:IsA("TextBox") then
            local txt = tostring(o.Text or "")
            local v = tonumber(txt:match("(%d+)%s*/"))
                or tonumber(txt:match("^%s*(%d+)%s*$"))
            if v and v >= 0 and v <= CONFIG.MAX_COINS + 10 then
                local p = o.Parent
                for _ = 1, 7 do
                    if not p then break end
                    local n = string.lower(p.Name)
                    if n:find("coin", 1, true) or n:find("bag", 1, true) then
                        bagLabel = o
                        lastBagText = txt
                        lastBagValue = v
                        return v
                    end
                    p = p.Parent
                end
            end
        end
    end
    return nil
end

local coinRemoteConn
local function bindCoinRemote()
    if coinRemoteConn then pcall(function() coinRemoteConn:Disconnect() end); coinRemoteConn = nil end
    pcall(function()
        local rs = ReplicatedStorage or game:GetService("ReplicatedStorage")
        local remotes = rs:FindFirstChild("Remotes")
        local gameplay = remotes and remotes:FindFirstChild("Gameplay")
        local remote = gameplay and gameplay:FindFirstChild("CoinCollected")
        if remote and remote:IsA("RemoteEvent") then
            coinRemoteConn = remote.OnClientEvent:Connect(function(a, b)
                local amount = tonumber(b) or tonumber(a)
                if amount then
                    state.hasBagUI = true
                    state.bag = math.max(state.bag, amount)
                end
            end)
        end
    end)
end

local function refreshBag()
    local ui = readBagFromUI()
    if ui ~= nil then
        state.hasBagUI = true
        if ui > state.bag then state.bag = ui end
    end
end

local function currentBag()
    if state.hasBagUI then return state.bag end
    return state.localBag
end

--// Flight
local function setCollision(enabled)
    local c = getChar(); if not c then return end
    for _, part in ipairs(c:GetDescendants()) do
        if part:IsA("BasePart") then pcall(function() part.CanCollide = not enabled end) end
    end
end

local function destroyFloatPart()
    if state.floatPart then pcall(function() state.floatPart:Destroy() end); state.floatPart = nil end
end

local function createFloatPart()
    destroyFloatPart()
    local root = getRoot()
    if not root or not root.Parent then return nil end
    local okCF, cf = pcall(function() return root.CFrame end)
    if not okCF then return nil end
    local p = Instance.new("Part")
    p.Name = "ASTERX_Float"
    p.Size = Vector3.new(1, 1, 1)
    p.Transparency = 1
    p.Anchored = true
    p.CanCollide = false
    p.CanTouch = false
    p.CanQuery = false
    p.CastShadow = false
    if not pcall(function() p.CFrame = cf end) then
        pcall(function() p:Destroy() end); return nil
    end
    p.Parent = workspace
    state.floatPart = p
    return p
end

-- v4.6: predefined function instead of closure per frame
local function doSetCFrame(root, dest)
    root.CFrame = dest
    root.AssemblyLinearVelocity = Vector3.zero
    root.AssemblyAngularVelocity = Vector3.zero
end

local function syncCharacterToFloat()
    if not state.floatActive then return end
    local c = LocalPlayer.Character
    if not c then return end
    local root = c:FindFirstChild("HumanoidRootPart") or c:FindFirstChild("Torso")
    if not root or not root.Parent then return end
    local fp = state.floatPart
    if not fp or not fp.Parent then return end
    local cam = workspace.CurrentCamera
    local yaw = 0
    if cam then
        local look = cam.CFrame.LookVector
        yaw = math.atan2(-look.X, -look.Z)
    end
    local dest = CFrame.new(fp.Position) * CFrame.Angles(math.pi / 2, yaw, 0)
    pcall(doSetCFrame, root, dest)
end

local function startFlight()
    if state.floatActive and state.floatPart and state.floatPart.Parent then return true end
    if not getRoot() then return false end
    state.floatActive = false
    if not createFloatPart() then return false end
    state.floatActive = true
    setCollision(true)
    local h = getHumanoid()
    if h then pcall(function() h.AutoRotate = false end) end
    if state.floatSync then pcall(function() state.floatSync:Disconnect() end); state.floatSync = nil end
    state.floatSync = RunService.Heartbeat:Connect(syncCharacterToFloat)
    return true
end

local function stopFlight()
    local t = state.activeTween
    state.activeTween = nil
    if t then pcall(function() t:Cancel() end) end
    local s = state.floatSync
    state.floatSync = nil
    if s then pcall(function() s:Disconnect() end) end
    state.floatActive = false
    local old = state.floatPart
    state.floatPart = nil
    if t then pcall(function() RunService.Heartbeat:Wait() end) end
    if old then pcall(function() old:Destroy() end) end
    setCollision(false)
    local h = getHumanoid()
    if h then pcall(function() h.PlatformStand = false; h.AutoRotate = true end) end
end

--// Collection
local function touchCoinSafe(coin, root)
    if not coin or not coin.Parent or not root or not root.Parent then return false end
    if type(firetouchinterest) ~= "function" then
        state.status = "firetouchinterest unavailable"
        return false
    end
    local okD, dist = pcall(function() return (root.Position - coin.Position).Magnitude end)
    if not okD or dist > CONFIG.TOUCH_RADIUS then return false end
    return pcall(function()
        firetouchinterest(root, coin, 0)
        task.wait(0.025 + math.random() * 0.03)
        firetouchinterest(root, coin, 1)
    end)
end

-- v4.6: duration-based tween wait (20Hz polling, no isLiveCoin in loop)
local function flyToCoinElaborate(coin, container)
    local root = getRoot()
    local fp = state.floatPart
    if not root or not root.Parent or not fp or not fp.Parent then return false end
    if not container or not container.Parent then return false end
    if not isLiveCoin(coin) then return false end
    local beforeBag = currentBag()
    local coinPos = coin.Position

    local jr = math.min(CONFIG.JITTER, math.max(0, CONFIG.TOUCH_RADIUS - 1.0))
    local jitter = Vector3.new(
        (math.random() - 0.5) * 2 * jr,
        (math.random() - 0.5) * 1.2,
        (math.random() - 0.5) * 2 * jr
    )
    local destination = coinPos + Vector3.new(0, CONFIG.LIFT, 0) + jitter
    local distance = (destination - fp.Position).Magnitude

    local factor = 1.0 - (math.random() * CONFIG.SPEED_VAR)
    local speed = math.max(8, CONFIG.BASE_SPEED * factor)
    local duration = math.max(0.1, distance / speed)

    local okT, tween = pcall(function()
        return TweenService:Create(fp, TweenInfo.new(duration, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut), {
            CFrame = CFrame.new(destination)
        })
    end)
    if not okT or not tween then return false end
    state.activeTween = tween
    if not pcall(function() tween:Play() end) then state.activeTween = nil; return false end

    -- Wait for tween (duration + buffer). Cheap polling at 20Hz, no pcall/PlaybackState.
    local endTime = tick() + duration + 0.1
    while tick() < endTime do
        if not state.running or not state.floatActive or not fp.Parent or not coin.Parent then
            pcall(function() tween:Cancel() end)
            if state.activeTween == tween then state.activeTween = nil end
            return false
        end
        task.wait(0.05)
    end
    if state.activeTween == tween then state.activeTween = nil end

    if not coin.Parent or not state.running or not state.floatActive then
        return false
    end
    syncCharacterToFloat()

    task.wait(0.015 + math.random() * 0.03)
    root = getRoot()
    if not root or not root.Parent or not coin.Parent or not fp.Parent then return false end
    touchCoinSafe(coin, root)

    -- Verify: coin.Parent first (cheap), then bag check
    local t0 = os.clock()
    local confirmed = false
    while state.running and os.clock() - t0 < 0.65 do
        if not coin.Parent then
            confirmed = true; break
        end
        refreshBag()
        if currentBag() > beforeBag then
            confirmed = true; break
        end
        task.wait(0.04)
    end

    if not confirmed then
        state.cooldown[coin] = os.clock() + 1.5
        state.status = "Coin not confirmed"
    else
        state.cooldown[coin] = nil
        state.stats.coins += 1
        markStatsDirty()
        if not state.hasBagUI then state.localBag += 1 end
        state.status = "Coin confirmed"
    end

    task.wait(CONFIG.POST_DELAY * (0.85 + math.random() * 0.3))
    return confirmed
end

--// KNIFE — Kill Competition (v4.5 strategy)
local KNIFE_PATTERNS = {"knife","faca","blade","dagger","sword","katana","stiletto","machete","adaga"}

local function isKnifeTool(tool)
    if not tool or not tool:IsA("Tool") then return false end
    local n = string.lower(tool.Name)
    for _, p in ipairs(KNIFE_PATTERNS) do
        if n:find(p, 1, true) then return true end
    end
    return false
end

local function findKnife()
    local c = getChar()
    if c then
        for _, obj in ipairs(c:GetChildren()) do
            if isKnifeTool(obj) then return obj end
        end
    end
    local bp = LocalPlayer:FindFirstChild("Backpack")
    if bp then
        for _, obj in ipairs(bp:GetChildren()) do
            if isKnifeTool(obj) then return obj end
        end
    end
    return nil
end

local function isEquipped(tool)
    local c = getChar()
    if not c or not tool then return false end
    return tool:IsDescendantOf(c)
end

local function ensureKnifeEquipped()
    local tool = findKnife()
    if not tool then return nil end
    if not isEquipped(tool) then
        local h = getHumanoid()
        if h then
            pcall(function() h:EquipTool(tool) end)
            task.wait(0.12)
        end
    end
    return tool
end

-- Track attacked targets (HP-independent "presumed dead")
local attackedRecently = setmetatable({}, { __mode = "k" })

local function markAttacked(model)
    if model then attackedRecently[model] = tick() end
end

local function isRecentlyAttacked(model)
    if not model then return false end
    local t = attackedRecently[model]
    if not t then return false end
    return (tick() - t) < CONFIG.KILL_GRACE
end

local function resetAttacked()
    attackedRecently = setmetatable({}, { __mode = "k" })
end

local function isEffectivelyAlive(model, hum)
    if not hum or hum.Health <= 0 then return false end
    if isRecentlyAttacked(model) then return false end
    local ok, st = pcall(function() return hum:GetState() end)
    if ok and st == Enum.HumanoidStateType.Dead then return false end
    return true
end

local function findKnifeTarget(maxDist)
    local root = getRoot()
    if not root then return nil, nil end
    local myChar = getChar()
    local myPlr = LocalPlayer
    local best, bestD
    local searchRadius = maxDist or CONFIG.KNIFE_TARGET_RADIUS

    for _, obj in ipairs(workspace:GetChildren()) do
        if obj ~= myChar and obj:IsA("Model") then
            local hum = obj:FindFirstChildOfClass("Humanoid")
            if hum and isEffectivelyAlive(obj, hum) then
                local hrp = obj:FindFirstChild("HumanoidRootPart")
                    or obj:FindFirstChild("Torso")
                    or obj:FindFirstChild("UpperTorso")
                if hrp then
                    local plr = Players:GetPlayerFromCharacter(obj)
                    if plr == nil or plr ~= myPlr then
                        local ok, d = pcall(function() return (hrp.Position - root.Position).Magnitude end)
                        if ok and d <= searchRadius and (not bestD or d < bestD) then
                            best, bestD = hrp, d
                        end
                    end
                end
            end
        end
    end
    return best, bestD
end

local function countAliveTargets()
    local count = 0
    local myChar = getChar()
    local myPlr = LocalPlayer
    for _, obj in ipairs(workspace:GetChildren()) do
        if obj ~= myChar and obj:IsA("Model") then
            local hum = obj:FindFirstChildOfClass("Humanoid")
            if hum and isEffectivelyAlive(obj, hum) then
                local hrp = obj:FindFirstChild("HumanoidRootPart")
                    or obj:FindFirstChild("Torso")
                    or obj:FindFirstChild("UpperTorso")
                if hrp then
                    local plr = Players:GetPlayerFromCharacter(obj)
                    if plr == nil or plr ~= myPlr then
                        count += 1
                    end
                end
            end
        end
    end
    return count
end

local lastCountCheck = 0
local lastCount = 999

local function getAliveCount()
    local now = tick()
    if now - lastCountCheck < CONFIG.SCAN_THROTTLE then
        return lastCount
    end
    lastCount = countAliveTargets()
    lastCountCheck = now
    return lastCount
end

local knifeCooldownUntil = 0

local function tryAttackKnife(targetPart)
    if tick() < knifeCooldownUntil then return false end
    if getAliveCount() <= 1 then
        state.status = "Last target preserved"
        return false
    end
    local tool = ensureKnifeEquipped()
    if not tool then
        state.status = "Knife not found"
        return false
    end
    local root = getRoot()
    if not root or not targetPart or not targetPart.Parent then return false end
    local okD, dist = pcall(function() return (root.Position - targetPart.Position).Magnitude end)
    if not okD or dist > CONFIG.KNIFE_RANGE then return false end

    local model = targetPart.Parent

    local ok = pcall(function() tool:Activate() end)
    if not ok then
        pcall(function()
            VirtualUser:CaptureController()
            VirtualUser:ClickButton1(Vector2.new(0, 0))
        end)
    end
    knifeCooldownUntil = tick() + CONFIG.KNIFE_COOLDOWN

    markAttacked(model)
    lastCountCheck = 0

    state.stats.knifeHits += 1
    markStatsDirty()

    state.status = string.format("Knife hit (%.0f studs)", dist)
    return true
end

-- v4.6: duration-based tween wait, no isLiveCoin polling
local function flyToTargetForKnife(targetPart)
    local root = getRoot()
    local fp = state.floatPart
    if not root or not fp then return false end
    if not targetPart or not targetPart.Parent then return false end
    local pos = targetPart.Position

    local offset = Vector3.new(
        (math.random() - 0.5) * 3,
        0.5,
        (math.random() - 0.5) * 3
    )
    local desired = pos + offset
    local dist = (desired - fp.Position).Magnitude
    if dist < 1 then return true end

    local speed = math.max(20, CONFIG.KNIFE_APPROACH_SPEED)
    local duration = math.max(0.05, dist / speed)
    local okT, tween = pcall(function()
        return TweenService:Create(fp, TweenInfo.new(duration, Enum.EasingStyle.Sine, Enum.EasingDirection.Out), {
            CFrame = CFrame.new(desired)
        })
    end)
    if not okT or not tween then return false end
    state.activeTween = tween
    if not pcall(function() tween:Play() end) then state.activeTween = nil; return false end

    local endTime = tick() + duration + 0.1
    while tick() < endTime do
        if not state.running or not state.floatActive or not fp.Parent then
            pcall(function() tween:Cancel() end)
            if state.activeTween == tween then state.activeTween = nil end
            return false
        end
        task.wait(0.05)
    end
    if state.activeTween == tween then state.activeTween = nil end
    syncCharacterToFloat()
    return true
end

local function knifeStep()
    if not CONFIG.KNIFE_ENABLED then return false end
    if tick() < knifeCooldownUntil then return true end
    local cnt = getAliveCount()
    if cnt <= 1 then
        state.status = string.format("Last target preserved (%d alive)", cnt)
        return false
    end
    local target, dist = findKnifeTarget()
    if not target then return false end

    if dist and dist > CONFIG.KNIFE_RANGE then
        state.status = string.format("Approaching target (%.0f studs, %d alive)", dist, cnt)
        if not state.floatActive then
            if not startFlight() then return false end
        end
        flyToTargetForKnife(target)
        local root = getRoot()
        if root and target and target.Parent then
            local okD2, dist2 = pcall(function() return (root.Position - target.Position).Magnitude end)
            if okD2 and dist2 <= CONFIG.KNIFE_RANGE then
                return tryAttackKnife(target)
            end
        end
        return true
    end
    return tryAttackKnife(target)
end

--// Reset
local function handleFullBag()
    if os.clock() - state.lastReset < 2 then return end
    state.lastReset = os.clock()
    state.status = "Limit reached; resetting"
    stopFlight()
    task.wait(0.4)
    local h = getHumanoid()
    if h and h.Health > 0 then pcall(function() h.Health = 0 end) end
    local ok = pcall(function() LocalPlayer.CharacterAdded:Wait() end)
    if ok and state.running then
        task.wait(1.2)
        state.bag = 0
        state.localBag = 0
        state.cooldown = {}
        state.stats.resets += 1
        markStatsDirty()
        state.status = "Respawn complete"
    end
end

--// Main loop
local function farmStep()
    local root = getRoot()
    if not root or not root.Parent then
        state.status = "Waiting for character"
        stopFlight()
        return
    end
    local active, container = inRound()
    if not active then
        state.status = "Waiting for round"
        if state.floatActive then stopFlight() end
        state.currentContainer = nil
        state.cooldown = {}
        resetAttacked()
        state.bag = 0
        state.localBag = 0
        task.wait(0.25)
        return
    end
    if state.currentContainer ~= container then
        state.currentContainer = container
        state.cooldown = {}
        resetAttacked()
        lastCountCheck = 0
        state.status = "New map"
    end
    refreshBag()
    if currentBag() >= CONFIG.MAX_COINS then
        if CONFIG.AUTO_RESET then
            handleFullBag()
        else
            state.running = false
            state.status = "Limit (Auto Reset OFF)"
        end
        return
    end
    if not state.floatActive and not startFlight() then
        state.status = "Failed to start movement"
        task.wait(0.2)
        return
    end
    local fp = state.floatPart
    if not fp or not fp.Parent then stopFlight(); startFlight(); return end

    if CONFIG.KNIFE_ENABLED then
        local handled = knifeStep()
        if handled then
            task.wait(CONFIG.LOOP_DELAY)
            return
        end
    end

    local coin, dist = pickCoin(fp.Position, CONFIG.MAX_TP_DIST, container)
    if not coin then
        state.status = "No coins in range"
        task.wait(0.12)
        return
    end
    state.status = string.format("Moving to coin (%.0f studs)", dist or 0)
    flyToCoinElaborate(coin, container)
end

local function farmLoop(gen)
    if state.busy then return end
    state.busy = true
    while state.running and gen == state.generation do
        local ok, err = pcall(farmStep)
        if not ok then
            state.status = "Error: " .. tostring(err):sub(1, 60)
            task.wait(0.3)
        else
            task.wait(CONFIG.LOOP_DELAY + math.random() * 0.04)
        end
    end
    state.busy = false
    if not state.running then stopFlight(); stopAfk(); state.status = "Idle" end
end

local function stopFarm()
    state.running = false
    state.generation = (state.generation or 0) + 1
    stopFlight()
    stopAfk()
    if coinRemoteConn then pcall(function() coinRemoteConn:Disconnect() end); coinRemoteConn = nil end
    state.status = "Idle"
    if statsDirty then pcall(saveStats) end
end

local function startFarm()
    if state.running then return end
    while state.busy do task.wait(0.03) end
    state.generation = (state.generation or 0) + 1
    local gen = state.generation
    state.running = true
    state.bag = readBagFromUI() or 0
    state.localBag = 0
    state.cooldown = {}
    -- v4.6: don't force fresh scan; rely on inRound's Parent check for cache invalidation
    lastCountCheck = 0
    if CONFIG.ANTI_AFK then startAfk() end
    bindCoinRemote()
    task.spawn(farmLoop, gen)
end

--// Respawn cleanup
local function onGone() pcall(stopFlight) end
LocalPlayer.CharacterRemoving:Connect(onGone)
LocalPlayer.CharacterAdded:Connect(function(char)
    task.wait(0.8)
    local h = char:WaitForChild("Humanoid", 5)
    if h then h.Died:Connect(onGone) end
    if state.running and inRound() then
        task.wait(0.4); startFlight()
    end
end)
if LocalPlayer.Character then
    local h = LocalPlayer.Character:FindFirstChildOfClass("Humanoid")
    if h then h.Died:Connect(onGone) end
end

--// ==================== GUI ====================
local COLORS = {
    bg      = Color3.fromRGB(6, 6, 8),
    panel   = Color3.fromRGB(18, 18, 22),
    panel2  = Color3.fromRGB(32, 32, 38),
    purple  = Color3.fromRGB(210, 210, 220),
    purpleD = Color3.fromRGB(75, 75, 85),
    white   = Color3.fromRGB(245, 245, 250),
    muted   = Color3.fromRGB(130, 130, 140),
    green   = Color3.fromRGB(160, 220, 180),
    amber   = Color3.fromRGB(230, 200, 130),
    red     = Color3.fromRGB(220, 110, 120),
    redD    = Color3.fromRGB(80, 30, 40),
}

local RISKY_PROPS = {
    GradientType = true,
    CornerRadius = true,
    ApplyStrokeMode = true,
    ClearTextOnFocus = true,
    TextWrapped = true,
    ScaleType = true,
    ImageTransparency = true,
    BorderSizePixel = true,
    AutoButtonColor = true,
    AnchorPoint = true,
    ZIndex = true,
    Active = true,
}

local function mk(cls, props, parent)
    local o = Instance.new(cls)
    if props then
        for k, v in pairs(props) do
            if RISKY_PROPS[k] then
                pcall(function() o[k] = v end)
            else
                o[k] = v
            end
        end
    end
    o.Parent = parent
    return o
end
local function round(o, r) mk("UICorner", { CornerRadius = UDim.new(0, r or 10) }, o) end
local function stroke(o, c, t)
    return mk("UIStroke", { Color = c or COLORS.purpleD, Thickness = t or 1, ApplyStrokeMode = Enum.ApplyStrokeMode.Border }, o)
end
local function lbl(parent, text, size, pos, fsize, color, bold, align)
    return mk("TextLabel", {
        BackgroundTransparency = 1, Text = text, Size = size, Position = pos,
        Font = bold and Enum.Font.GothamBold or Enum.Font.GothamMedium,
        TextSize = fsize or 13, TextColor3 = color or COLORS.white,
        TextXAlignment = align or Enum.TextXAlignment.Left,
        TextYAlignment = Enum.TextYAlignment.Center,
    }, parent)
end

local buttonBase = setmetatable({}, { __mode = "k" })
local function setBase(b, c) buttonBase[b] = c; b.BackgroundColor3 = c end
local function btn(parent, text, size, pos)
    local b = mk("TextButton", {
        Size = size, Position = pos,
        BackgroundColor3 = COLORS.panel2,
        BorderSizePixel = 0, Text = text, TextColor3 = COLORS.white,
        Font = Enum.Font.GothamBold, TextSize = 12,
        AutoButtonColor = false, Active = true, ZIndex = 2,
    }, parent)
    round(b, 8); stroke(b, COLORS.purpleD, 1)
    buttonBase[b] = COLORS.panel2
    b.MouseEnter:Connect(function()
        TweenService:Create(b, TweenInfo.new(0.1), { BackgroundColor3 = Color3.fromRGB(46, 46, 56) }):Play()
    end)
    b.MouseLeave:Connect(function()
        TweenService:Create(b, TweenInfo.new(0.1), { BackgroundColor3 = buttonBase[b] or COLORS.panel2 }):Play()
    end)
    return b
end

local function getUiParent()
    if type(gethui) == "function" then
        local ok, h = pcall(gethui)
        if ok and h then return h end
    end
    return PlayerGui
end
local UI_PARENT = getUiParent()

local gui = Instance.new("ScreenGui")
gui.Name = "ASTERX"
gui.ResetOnSpawn = false
gui.IgnoreGuiInset = true
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.DisplayOrder = 999999
gui.Enabled = true
local okP = pcall(function() gui.Parent = UI_PARENT end)
if not okP or not gui.Parent then gui.Parent = PlayerGui end
ENV._ASTERX_GUI = gui
ENV._VOID_HUB_GUI = gui

local toastGui = Instance.new("ScreenGui")
toastGui.Name = "ASTERX_Toast"
toastGui.ResetOnSpawn = false
toastGui.IgnoreGuiInset = true
toastGui.DisplayOrder = 1000000
local okT = pcall(function() toastGui.Parent = UI_PARENT end)
if not okT or not toastGui.Parent then toastGui.Parent = PlayerGui end
ENV._ASTERX_TOAST = toastGui
ENV._VOID_HUB_TOAST = toastGui

local toastSerial = 0
local function toast(text, color)
    toastSerial += 1
    local row = (toastSerial - 1) % 5
    local msg = tostring(text)
    local width = math.clamp(80 + #msg * 6, 210, 340)
    local fr = mk("Frame", {
        Size = UDim2.fromOffset(width, 34),
        Position = UDim2.new(1, 30, 0, 20 + row * 42),
        AnchorPoint = Vector2.new(1, 0),
        BackgroundColor3 = COLORS.panel,
        BorderSizePixel = 0, Active = false,
    }, toastGui)
    round(fr, 8); stroke(fr, color or COLORS.purple, 1)
    mk("Frame", {
        Size = UDim2.new(0, 4, 1, -10), Position = UDim2.fromOffset(6, 5),
        BackgroundColor3 = color or COLORS.purple, BorderSizePixel = 0,
    }, fr)
    local tl = lbl(fr, msg, UDim2.new(1, -24, 1, 0), UDim2.fromOffset(18, 0), 11, COLORS.white, true)
    tl.TextWrapped = true
    TweenService:Create(fr, TweenInfo.new(0.22, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
        Position = UDim2.new(1, -16, 0, 20 + row * 42),
    }):Play()
    task.delay(2.5, function()
        if not fr.Parent then return end
        local y = fr.Position.Y.Offset
        local tw = TweenService:Create(fr, TweenInfo.new(0.22, Enum.EasingStyle.Quad, Enum.EasingDirection.In), {
            Position = UDim2.new(1, 34, 0, y),
        })
        tw.Completed:Connect(function() pcall(function() fr:Destroy() end) end)
        tw:Play()
    end)
end

-- Main window
local main = mk("Frame", {
    Size = UDim2.fromOffset(380, 468),
    Position = UDim2.new(0.5, -190, 0.5, -234),
    BackgroundColor3 = COLORS.bg,
    BorderSizePixel = 0,
    Active = false,
    ClipsDescendants = true,
    ZIndex = 1,
}, gui)
round(main, 14)
local mainStroke = stroke(main, COLORS.purple, 2)

TweenService:Create(mainStroke,
    TweenInfo.new(3.5, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true),
    { Thickness = 2.8 }):Play()

-- ==================== BACKGROUND (v4.6: slower tweens) ====================
mk("UIGradient", {
    Rotation = 135,
    Color = ColorSequence.new({
        ColorSequenceKeypoint.new(0.00, Color3.fromRGB(4, 4, 6)),
        ColorSequenceKeypoint.new(0.35, Color3.fromRGB(20, 20, 28)),
        ColorSequenceKeypoint.new(0.50, Color3.fromRGB(32, 32, 42)),
        ColorSequenceKeypoint.new(0.65, Color3.fromRGB(20, 20, 28)),
        ColorSequenceKeypoint.new(1.00, Color3.fromRGB(4, 4, 6)),
    }),
}, main)

do
    local rotFrame = mk("Frame", {
        Size = UDim2.new(1, 0, 1, 0),
        BackgroundColor3 = Color3.fromRGB(150, 150, 170),
        BackgroundTransparency = 0,
        BorderSizePixel = 0,
        ZIndex = 1,
    }, main)
    round(rotFrame, 14)
    local rotGrad = mk("UIGradient", {
        Rotation = 0,
        Transparency = NumberSequence.new({
            NumberSequenceKeypoint.new(0.00, 0.93),
            NumberSequenceKeypoint.new(0.30, 0.99),
            NumberSequenceKeypoint.new(0.50, 0.88),
            NumberSequenceKeypoint.new(0.70, 0.99),
            NumberSequenceKeypoint.new(1.00, 0.93),
        }),
    }, rotFrame)
    pcall(function()
        -- v4.6: 60s instead of 30s
        TweenService:Create(rotGrad,
            TweenInfo.new(60, Enum.EasingStyle.Linear, Enum.EasingDirection.InOut, -1, false),
            { Rotation = 360 }):Play()
    end)
end

do
    local sweep = mk("Frame", {
        Size = UDim2.new(0.45, 0, 2.4, 0),
        Position = UDim2.new(-0.6, 0, -0.7, 0),
        BackgroundColor3 = Color3.fromRGB(180, 180, 200),
        BackgroundTransparency = 0.86,
        Rotation = -24,
        BorderSizePixel = 0,
        ZIndex = 1,
    }, main)
    mk("UIGradient", {
        Transparency = NumberSequence.new({
            NumberSequenceKeypoint.new(0.0, 1.0),
            NumberSequenceKeypoint.new(0.5, 0.82),
            NumberSequenceKeypoint.new(1.0, 1.0),
        }),
    }, sweep)
    pcall(function()
        -- v4.6: 20s instead of 8s
        TweenService:Create(sweep,
            TweenInfo.new(20, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true),
            { Position = UDim2.new(1.15, 0, -0.7, 0) }):Play()
    end)
end

for i = -3, 14 do
    local trans = 0.93 + (i % 3) * 0.008
    mk("Frame", {
        Size = UDim2.new(1.8, 0, 0, 1),
        Position = UDim2.new(-0.35, 0, i * 0.07, 0),
        BackgroundColor3 = Color3.fromRGB(150, 150, 160),
        BackgroundTransparency = trans,
        BorderSizePixel = 0,
        Rotation = -24,
        ZIndex = 1,
    }, main)
end

local function addVignette(rot)
    local v = mk("Frame", {
        Size = UDim2.new(1, 0, 1, 0),
        BackgroundColor3 = Color3.fromRGB(0, 0, 0),
        BorderSizePixel = 0,
        ZIndex = 1,
    }, main)
    mk("UIGradient", {
        Rotation = rot,
        Transparency = NumberSequence.new({
            NumberSequenceKeypoint.new(0.0, 0.45),
            NumberSequenceKeypoint.new(0.3, 0.92),
            NumberSequenceKeypoint.new(0.7, 0.92),
            NumberSequenceKeypoint.new(1.0, 0.45),
        }),
    }, v)
    round(v, 14)
end
addVignette(0)
addVignette(90)

task.wait(0)

-- ==================== TOP BAR ====================
local top = mk("Frame", {
    Size = UDim2.new(1, 0, 0, 54),
    BackgroundTransparency = 1,
    Active = true,
    ZIndex = 3,
}, main)

local titleLbl = mk("TextLabel", {
    Size = UDim2.new(1, -90, 0, 34),
    Position = UDim2.fromOffset(14, 0),
    BackgroundTransparency = 1,
    Text = "A S T E R X",
    Font = Enum.Font.Jura,
    TextSize = 32,
    TextColor3 = Color3.fromRGB(240, 240, 245),
    TextXAlignment = Enum.TextXAlignment.Left,
    TextYAlignment = Enum.TextYAlignment.Center,
    ZIndex = 4,
}, top)
mk("UIGradient", {
    Rotation = 90,
    Color = ColorSequence.new({
        ColorSequenceKeypoint.new(0.00, Color3.fromRGB(255, 255, 255)),
        ColorSequenceKeypoint.new(0.30, Color3.fromRGB(200, 200, 210)),
        ColorSequenceKeypoint.new(0.50, Color3.fromRGB(70, 70, 80)),
        ColorSequenceKeypoint.new(0.55, Color3.fromRGB(120, 120, 130)),
        ColorSequenceKeypoint.new(0.75, Color3.fromRGB(200, 200, 210)),
        ColorSequenceKeypoint.new(1.00, Color3.fromRGB(245, 245, 250)),
    }),
}, titleLbl)
mk("UIStroke", {
    Color = Color3.fromRGB(0, 0, 0),
    Thickness = 1.5,
    ApplyStrokeMode = Enum.ApplyStrokeMode.Contextual,
}, titleLbl)

lbl(top, "// B O U N D A R Y   E D I T I O N   v 4.6",
    UDim2.new(1, -90, 0, 14), UDim2.fromOffset(18, 34), 9, COLORS.muted, true)

local closeB = btn(top, "×", UDim2.fromOffset(30, 28), UDim2.new(1, -42, 0, 12))
closeB.TextSize = 18
closeB.MouseButton1Click:Connect(function()
    if statsDirty then pcall(saveStats) end
    gui.Enabled = false
    toast("GUI hidden — " .. tostring(CONFIG.KEYBIND.Name) .. " reopens", COLORS.muted)
end)
mk("Frame", {
    Size = UDim2.new(1, -28, 0, 1), Position = UDim2.fromOffset(14, 54),
    BackgroundColor3 = COLORS.purpleD, BorderSizePixel = 0,
}, main)

task.wait(0)

-- ==================== TABS ====================
local tabBar = mk("Frame", {
    Size = UDim2.new(1, -28, 0, 32), Position = UDim2.fromOffset(14, 64),
    BackgroundTransparency = 1, Active = false, ZIndex = 2,
}, main)
local pages = {}
local function makePage(name)
    local p = mk("Frame", {
        Name = name, Size = UDim2.new(1, -28, 1, -110), Position = UDim2.fromOffset(14, 104),
        BackgroundTransparency = 1, Visible = false, Active = false, ZIndex = 2,
    }, main)
    pages[name] = p
    return p
end
local pageFarm = makePage("Farm")
local pageCal = makePage("Calibration")
local pageAbout = makePage("About")

local TABS = { "Farm", "Calibration", "About" }
local tabBtns = {}
local function showPage(name)
    for n, p in pairs(pages) do p.Visible = (n == name) end
    for n, b in pairs(tabBtns) do setBase(b, n == name and COLORS.purpleD or COLORS.panel2) end
end
for i, name in ipairs(TABS) do
    local b = btn(tabBar, name, UDim2.new(1/3, -4, 1, 0), UDim2.new((i - 1)/3, (i - 1) * 2, 0, 0))
    tabBtns[name] = b
    b.MouseButton1Click:Connect(function() showPage(name) end)
end

task.wait(0)

-- ==================== CHECKBOX HELPER ====================
local function checkboxRow(parent, y, title, getVal, setVal)
    local row = mk("TextButton", {
        Size = UDim2.new(1, 0, 0, 26),
        Position = UDim2.fromOffset(0, y),
        BackgroundTransparency = 1,
        Text = "", AutoButtonColor = false,
        Active = true, ZIndex = 2,
    }, parent)
    lbl(row, title, UDim2.new(1, -36, 1, 0), UDim2.fromOffset(2, 0), 11, COLORS.white, true)
    local box = mk("Frame", {
        Size = UDim2.fromOffset(22, 22),
        Position = UDim2.new(1, -24, 0.5, -11),
        BackgroundColor3 = COLORS.panel2,
        BorderSizePixel = 0, Active = false,
    }, row)
    round(box, 5)
    stroke(box, COLORS.purpleD, 1)
    local check = lbl(box, "", UDim2.new(1, 0, 1, 0), UDim2.fromOffset(0, 0), 15, COLORS.green, true, Enum.TextXAlignment.Center)
    local function render()
        local on = getVal()
        check.Text = on and "✓" or ""
        box.BackgroundColor3 = on and COLORS.purpleD or COLORS.panel2
    end
    row.MouseButton1Click:Connect(function()
        setVal(not getVal())
        render()
    end)
    render()
    return render
end

-- ==================== FARM PAGE ====================
lbl(pageFarm, "MODE PRESETS", UDim2.new(1, 0, 0, 16), UDim2.fromOffset(2, 0), 10, COLORS.muted, true)
local modeRow = mk("Frame", {
    Size = UDim2.new(1, 0, 0, 30), Position = UDim2.fromOffset(0, 18), BackgroundTransparency = 1, Active = false,
}, pageFarm)
local function selectMode(name, cap)
    CONFIG.MAX_COINS = cap
    state.status = string.format("Mode %s (%d coins)", name, cap)
    toast(string.format("Limit: %d coins", cap), COLORS.purple)
end
local m1 = btn(modeRow, "Ordinary 40", UDim2.new(1/3, -4, 1, 0), UDim2.new(0, 0, 0, 0))
local m2 = btn(modeRow, "Elite 50", UDim2.new(1/3, -4, 1, 0), UDim2.new(1/3, 2, 0, 0))
local m3 = btn(modeRow, "Custom", UDim2.new(1/3, -4, 1, 0), UDim2.new(2/3, 4, 0, 0))
m1.MouseButton1Click:Connect(function() selectMode("Ordinary", 40) end)
m2.MouseButton1Click:Connect(function() selectMode("Elite", 50) end)
m3.MouseButton1Click:Connect(function() selectMode("Custom", CONFIG.MAX_COINS) end)

local startBtn = btn(pageFarm, "START FARM", UDim2.new(1, 0, 0, 46), UDim2.fromOffset(0, 58))
startBtn.TextSize = 15

local progTrack = mk("Frame", {
    Size = UDim2.new(1, 0, 0, 16), Position = UDim2.fromOffset(0, 116),
    BackgroundColor3 = COLORS.panel2, BorderSizePixel = 0, Active = false,
}, pageFarm)
round(progTrack, 8)
local progFill = mk("Frame", {
    Size = UDim2.new(0, 0, 1, 0), BackgroundColor3 = COLORS.purple, BorderSizePixel = 0, Active = false,
}, progTrack)
round(progFill, 8)
mk("UIGradient", { Color = ColorSequence.new(COLORS.purple, Color3.fromRGB(235, 235, 245)) }, progFill)
local progText = lbl(progTrack, "0 / 40", UDim2.new(1, 0, 1, 0), UDim2.fromOffset(0, 0), 10, COLORS.white, true, Enum.TextXAlignment.Center)

local statusCard = mk("Frame", {
    Size = UDim2.new(1, 0, 0, 46), Position = UDim2.fromOffset(0, 142),
    BackgroundColor3 = COLORS.panel, BorderSizePixel = 0, Active = false,
}, pageFarm)
round(statusCard, 8); stroke(statusCard, COLORS.purpleD, 1)
local dot = mk("Frame", {
    Size = UDim2.fromOffset(10, 10), Position = UDim2.fromOffset(12, 18),
    BackgroundColor3 = COLORS.muted, BorderSizePixel = 0, Active = false,
}, statusCard)
round(dot, 5)
local statusLbl = lbl(statusCard, "Status: Idle", UDim2.new(1, -40, 1, -8), UDim2.fromOffset(30, 5), 11, COLORS.muted, false)
statusLbl.TextWrapped = true

local function statBox(x, caption)
    local f = mk("Frame", {
        Size = UDim2.fromOffset(82, 44), Position = UDim2.fromOffset(x, 200),
        BackgroundColor3 = COLORS.panel, BorderSizePixel = 0, Active = false,
    }, pageFarm)
    round(f, 8); stroke(f, COLORS.purpleD, 1)
    local val = lbl(f, "0", UDim2.new(1, -8, 0, 22), UDim2.fromOffset(4, 4), 15, COLORS.purple, true, Enum.TextXAlignment.Center)
    local cap = lbl(f, caption, UDim2.new(1, -8, 0, 14), UDim2.fromOffset(4, 25), 7, COLORS.muted, true, Enum.TextXAlignment.Center)
    return val
end
local statCoins  = statBox(0,   "COINS")
local statResets = statBox(86,  "RESETS")
local statSpeed  = statBox(172, "SPEED")
local statKnife  = statBox(258, "KNIFE")

checkboxRow(pageFarm, 252, "Auto Reset when bag is full",
    function() return CONFIG.AUTO_RESET end,
    function(v)
        CONFIG.AUTO_RESET = v
        toast("Auto Reset: " .. (v and "ON" or "OFF"), v and COLORS.green or COLORS.amber)
    end)

checkboxRow(pageFarm, 278, "Kill Competition",
    function() return CONFIG.KNIFE_ENABLED end,
    function(v)
        CONFIG.KNIFE_ENABLED = v
        toast("Kill Competition: " .. (v and "ON" or "OFF"), v and COLORS.green or COLORS.amber)
    end)

local tip = lbl(pageFarm,
    "Elaborate movement (Sine + jitter + variation). Distance validated before touch. Kill Competition: equips + Activate() with 0.85s cooldown, preserving the last alive target. Counter is per-attack (uses Kills leaderstat if present). Adjust in the Calibration tab.",
    UDim2.new(1, -4, 0, 46), UDim2.fromOffset(2, 306), 10, COLORS.muted, false)
tip.TextWrapped = true
tip.TextYAlignment = Enum.TextYAlignment.Top

task.wait(0)

-- ==================== CALIBRATION PAGE ====================
local function rowControl(parent, y, title, hint, min, max, step, getVal, setVal)
    lbl(parent, title, UDim2.new(1, 0, 0, 15), UDim2.fromOffset(2, y), 11, COLORS.white, true)
    lbl(parent, hint, UDim2.new(1, 0, 0, 12), UDim2.fromOffset(2, y + 15), 9, COLORS.muted, false)
    local minus = btn(parent, "-", UDim2.fromOffset(34, 28), UDim2.fromOffset(0, y + 30))
    local box = mk("TextBox", {
        Size = UDim2.fromOffset(92, 28), Position = UDim2.fromOffset(40, y + 30),
        BackgroundColor3 = COLORS.panel2, BorderSizePixel = 0,
        Text = tostring(getVal()), TextColor3 = COLORS.white,
        Font = Enum.Font.GothamBold, TextSize = 13,
        ClearTextOnFocus = false, TextXAlignment = Enum.TextXAlignment.Center,
        Active = true, ZIndex = 2,
    }, parent)
    round(box, 7); stroke(box, COLORS.purpleD, 1)
    local plus = btn(parent, "+", UDim2.fromOffset(34, 28), UDim2.fromOffset(138, y + 30))
    local function apply(v)
        v = math.clamp(math.floor((tonumber(v) or getVal()) * 100 + 0.5) / 100, min, max)
        setVal(v); box.Text = tostring(v)
    end
    minus.MouseButton1Click:Connect(function() apply(getVal() - step) end)
    plus.MouseButton1Click:Connect(function() apply(getVal() + step) end)
    box.FocusLost:Connect(function() apply(box.Text) end)
    return box, apply
end

rowControl(pageCal, 0, "BASE SPEED", "Initial test speed: 28 studs/s", 8, 120, 2,
    function() return CONFIG.BASE_SPEED end,
    function(v) CONFIG.BASE_SPEED = v end)
rowControl(pageCal, 68, "TOUCH RADIUS", "Common touch limit: 8.0 studs", 4, 20, 0.5,
    function() return CONFIG.TOUCH_RADIUS end,
    function(v) CONFIG.TOUCH_RADIUS = v end)
rowControl(pageCal, 136, "DEST JITTER", "Destination jitter (studs)", 0, 8, 0.5,
    function() return CONFIG.JITTER end,
    function(v) CONFIG.JITTER = v end)
rowControl(pageCal, 204, "POST-COIN DELAY", "Delay after collection (s)", 0.05, 1.0, 0.05,
    function() return CONFIG.POST_DELAY end,
    function(v) CONFIG.POST_DELAY = v end)

local saveCal = btn(pageCal, "SAVE CONFIG", UDim2.new(1, 0, 0, 32), UDim2.fromOffset(0, 276))
saveCal.MouseButton1Click:Connect(function()
    local payload = {
        _version = 1,
        BASE_SPEED   = CONFIG.BASE_SPEED,
        TOUCH_RADIUS = CONFIG.TOUCH_RADIUS,
        JITTER       = CONFIG.JITTER,
        POST_DELAY   = CONFIG.POST_DELAY,
        MAX_COINS    = CONFIG.MAX_COINS,
        AUTO_RESET   = CONFIG.AUTO_RESET,
        KNIFE_ENABLED        = CONFIG.KNIFE_ENABLED,
        KNIFE_COOLDOWN       = CONFIG.KNIFE_COOLDOWN,
        KNIFE_RANGE          = CONFIG.KNIFE_RANGE,
        KNIFE_APPROACH_SPEED = CONFIG.KNIFE_APPROACH_SPEED,
        KNIFE_TARGET_RADIUS  = CONFIG.KNIFE_TARGET_RADIUS,
        KILL_GRACE           = CONFIG.KILL_GRACE,
        SCAN_THROTTLE        = CONFIG.SCAN_THROTTLE,
        USE_KILLS_LEADERSTAT = CONFIG.USE_KILLS_LEADERSTAT,
    }
    if type(getgenv) == "function" then
        pcall(function() getgenv().VOID_HUB_CONFIG = payload end)
    end
    local ok = writeJson(CONFIG_FILE, payload)
    if ok then
        toast("Config saved to disk", COLORS.green)
    else
        toast("writefile unavailable — this session only", COLORS.amber)
    end
end)

task.wait(0)

-- ==================== ABOUT PAGE ====================
lbl(pageAbout, "ASTERX // v4.6", UDim2.new(1, 0, 0, 28), UDim2.fromOffset(2, 4), 19, COLORS.purple, true)
local aboutTxt = lbl(pageAbout,
    "ASTERX — Boundary Edition v4.6\n\n• Elaborate movement (Sine InOut Tween + variation + jitter)\n• Touch with real distance validation\n• Kill Competition: preserves last alive target via attackedRecently (HP-independent), counter per-attack with optional Kills leaderstat sync\n• Disk persistence (config + coins/resets/knifeHits)\n• Animated procedural background (slowed for performance)\n• Throttled workspace scans (0.3s) + hot-path optimizations\n• No persistent PlatformStand\n• Cleanup on Died/CharacterRemoving\n\nKeybind: INSERT (toggle).\nUse Calibration to test the detector boundary.",
    UDim2.new(1, -4, 0, 260), UDim2.fromOffset(2, 38), 11, COLORS.muted, false)
aboutTxt.TextWrapped = true
aboutTxt.TextYAlignment = Enum.TextYAlignment.Top

-- Drag
local function makeDrag(frame, handle)
    local dragging, dragInput, startPos, startFramePos
    handle.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            startPos = input.Position
            startFramePos = frame.Position
            input.Changed:Connect(function()
                if input.UserInputState == Enum.UserInputState.End then dragging = false end
            end)
        end
    end)
    handle.InputChanged:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch then
            dragInput = input
        end
    end)
    UserInputService.InputChanged:Connect(function(input)
        if dragging and input == dragInput then
            local d = input.Position - startPos
            frame.Position = UDim2.new(startFramePos.X.Scale, startFramePos.X.Offset + d.X,
                startFramePos.Y.Scale, startFramePos.Y.Offset + d.Y)
        end
    end)
end
makeDrag(main, top)

startBtn.MouseButton1Click:Connect(function()
    if state.running then
        stopFarm(); toast("Farm stopped", COLORS.amber)
    else
        startFarm(); toast("Farm started (ASTERX v4.6)", COLORS.green)
    end
end)

UserInputService.InputBegan:Connect(function(input, processed)
    if processed then return end
    if UserInputService:GetFocusedTextBox() then return end
    if input.KeyCode == CONFIG.KEYBIND then
        gui.Enabled = not gui.Enabled
    end
end)

-- UI update loop
local uiAlive = true
gui.Destroying:Connect(function() uiAlive = false end)
task.spawn(function()
    while uiAlive and gui.Parent do
        pcall(function()
            local bag = currentBag()
            local limit = CONFIG.MAX_COINS
            progText.Text = string.format("%d / %d", bag, limit)
            local ratio = limit > 0 and math.clamp(bag / limit, 0, 1) or 0
            progFill.Size = UDim2.new(ratio, 0, 1, 0)
            statusLbl.Text = "Status: " .. tostring(state.status)
            if state.running then
                startBtn.Text = "STOP FARM"
                setBase(startBtn, COLORS.redD)
                dot.BackgroundColor3 = COLORS.green
            else
                startBtn.Text = "START FARM"
                setBase(startBtn, COLORS.panel2)
                dot.BackgroundColor3 = COLORS.muted
            end
            statCoins.Text  = tostring(state.stats.coins)
            statResets.Text = tostring(state.stats.resets)
            statSpeed.Text  = string.format("%.0f-%.0f", CONFIG.BASE_SPEED * (1 - CONFIG.SPEED_VAR), CONFIG.BASE_SPEED)
            statKnife.Text  = tostring(getKillsDisplay())
        end)
        task.wait(0.2)
    end
end)

-- Auto-save
task.spawn(function()
    while gui.Parent do
        task.wait(3)
        if statsDirty then pcall(saveStats) end
    end
end)

showPage("Farm")
toast("ASTERX loaded (v4.6)", COLORS.purple)

-- v4.6: pre-warm bag + round cache at load
task.spawn(function()
    for _ = 1, 10 do
        if readBagFromUI() ~= nil then break end
        task.wait(0.5)
    end
    -- Pre-scan container so first START FARM doesn't pay the full scan
    inRound()
    -- Pre-warm alive count if knife is enabled
    if CONFIG.KNIFE_ENABLED then
        countAliveTargets()
    end
end)

local handle = {
    start = startFarm, stop = stopFarm,
    show = function() gui.Enabled = true end,
    hide = function() gui.Enabled = false end,
    state = state, config = CONFIG,
    saveConfig = function() return writeJson(CONFIG_FILE, CONFIG) end,
    saveStats = saveStats,
    getAliveCount = countAliveTargets,
    getKillsDisplay = getKillsDisplay,
    resetAttacked = resetAttacked,
}
ENV.ASTERX = handle
ENV.VOID_HUB = handle

print(string.format("[ASTERX] Loaded v4.6 | BASE_SPEED=%d | RADIUS=%.1f | JITTER=%.1f | AUTO_RESET=%s | KNIFE=%s | KILL_GRACE=%.1fs",
    CONFIG.BASE_SPEED, CONFIG.TOUCH_RADIUS, CONFIG.JITTER,
    tostring(CONFIG.AUTO_RESET), tostring(CONFIG.KNIFE_ENABLED), CONFIG.KILL_GRACE))
