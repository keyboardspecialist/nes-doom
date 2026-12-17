-- E1M1: real WAD content through the Option C BX3D VQ codebook perspective-
-- sheared pipeline. Structural asserts on the compose buffer at player start
-- plus a cheap enclosed vantage.
-- Option C CHR banks: 0-10=Bayer sloped silhouettes, 11-59=VQ codebook WAD
-- textures (5 perspective slopes), 60=flats + 10-level floor / 4-level ceil.
local frames = 0
local MT = nil
local secPalBase = nil
local slopedSeamSeen = 0

local function fail(msg)
  print("E1M1 FAIL: " .. msg)
  emu.stop(1)
end

local function readCol(col)
  local base = emu.read(0x13, MT) == 0 and 0x6000 or 0x6500
  local nt, ex = {}, {}
  for r = 0, 19 do
    nt[r] = emu.read(base + col * 20 + r, MT)
    ex[r] = emu.read(base + 0x280 + col * 20 + r, MT)
  end
  return nt, ex
end

local function isWall(v)
  local bank = v % 64
  return v ~= 0 and bank <= 59
end

local function isCeilTile(nt, ex)
  return ex == 0xBC and (nt == 4 or (nt >= 159 and nt <= 162))
end

local function isFloorTile(nt, ex)
  return (ex == 0xBC or ex == 0xFC) and (nt == 2 or (nt >= 149 and nt <= 158))
end

emu.addEventCallback(function()
  emu.setInput({start = frames < 10, up = frames > 320 and frames <= 650}, 0)
end, emu.eventType.inputPolled)

emu.addEventCallback(function()
  frames = frames + 1
  MT = emu.memType.nesDebug

  local actualPal = emu.read(0x64, MT) + 256 * emu.read(0x65, MT)
  if not secPalBase and actualPal ~= 0 then
    secPalBase = actualPal - emu.read(0x66, MT) * 16
  end
  local expectedPal = secPalBase and secPalBase + emu.read(0x66, MT) * 16
  if expectedPal and actualPal ~= expectedPal then
    return fail(string.format("palette pointer %04X != displayed sector %d (%04X, base %04X)",
      actualPal, emu.read(0x66, MT), expectedPal, secPalBase))
  end

  if frames > 120 then
    local base = emu.read(0x13, MT) == 0 and 0x6000 or 0x6500
    for i = 0, 639 do
      local bank = emu.read(base + 0x280 + i, MT) % 64
      if bank >= 1 and bank <= 10 then slopedSeamSeen = slopedSeamSeen + 1 end
    end
  end

  if frames == 200 then
    -- player start, facing north up the hangar: ceiling band, Option A walls,
    -- and Bayer-dithered floor gradient
    if emu.read(0x8F, MT) ~= 0xC5 then return fail("ZP canary") end
    local pf = emu.read(0x80, MT)
    print(string.format("start view: pass_frames=%d segs=%d cols=%d sides=%d",
      pf, emu.read(0x82, MT), emu.read(0x81, MT), emu.read(0x83, MT)))
    if pf > 19 then return fail("start view slower than measured envelope") end
    local found = 0
    for _, c in ipairs({ 4, 10, 16, 22, 28 }) do
      local nt, ex = readCol(c)
      local hasCeil, hasWall, hasFloor = false, false, false
      for r = 0, 19 do
        if isCeilTile(nt[r], ex[r]) then hasCeil = true end
        if isFloorTile(nt[r], ex[r]) then hasFloor = true end
        if isWall(ex[r]) then hasWall = true end
      end
      if hasCeil and hasWall and hasFloor then found = found + 1 end
    end
    if found < 4 then
      return fail("start view lacks ceiling/wall/floor structure (" .. found .. "/5)")
    end
    -- move to an enclosed vantage: near the west wall looking west
    emu.write(0x30, 0x33, MT); emu.write(0x31, 0x1C, MT)
    emu.write(0x35, 0x80, MT); emu.write(0x34, 0x00, MT)
  end

  if frames == 320 then
    local pf = emu.read(0x80, MT)
    print(string.format("near-wall view: pass_frames=%d", pf))
    if pf > 10 then return fail("enclosed view slower than measured envelope") end
    if emu.read(0x8F, MT) ~= 0xC5 then return fail("ZP canary after teleport") end
    -- Return to the start and walk forward to exercise perspective-sloped seams.
    emu.write(0x30, 0x9A, MT); emu.write(0x31, 0x31, MT)
    emu.write(0x32, 0x33, MT); emu.write(0x33, 0x23, MT)
    emu.write(0x34, 0x00, MT); emu.write(0x35, 0x40, MT)
  end

  if frames == 700 then
    if slopedSeamSeen == 0 then return fail("Option A perspective seams/edges were never displayed") end
    local flips = emu.read(0x14, MT) + 256 * emu.read(0x15, MT)
    print(string.format("E1M1 PASS (flips=%d in %d frames, perspective seam/edge cells=%d)",
      flips, frames, slopedSeamSeen))
    emu.stop(0)
  end
end, emu.eventType.endFrame)
