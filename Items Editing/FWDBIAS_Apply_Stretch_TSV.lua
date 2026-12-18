-- @description FWDBIAS Apply Stretch Markers from TSV
-- @author Josh Caldwell (FWDBIAS Labs)
-- @version 1.0.0
-- @changelog
--   + Initial release.
-- @about
--   Non-destructively replaces stretch markers on selected audio items using a two-column TSV file (`dst_sec<TAB>src_sec`). Probes each take's `D_STARTOFFS` automatically and enables `B_PPITCH` (preserve pitch).
--
--   Interactive mode: select one or more audio items, run this action, and choose a TSV file.
--
--   Batch mode (optional): if `fwdbias_stretch_manifest.tsv` exists in `/tmp` (or `$TMPDIR` / `%TEMP%`), each line (`track_index_0based<TAB>tsv_path`) is applied without dialogs and the manifest is removed.
--
--   Shared as-is under the MIT License. Developed with agentic programming tools.

local function load_tsv(path)
  local rows = {}
  local f = io.open(path, "r")
  if not f then return nil end
  for line in f:lines() do
    local d, s = line:match("([%-%.%d]+)\t([%-%.%d]+)")
    if d and s then
      rows[#rows + 1] = { tonumber(d), tonumber(s) }
    end
  end
  f:close()
  return rows
end

local function apply_rows_to_item(item, rows)
  local take = reaper.GetActiveTake(item)
  if not take or reaper.TakeIsMIDI(take) then return false end

  reaper.SetMediaItemTakeInfo_Value(take, "B_PPITCH", 1)

  local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
  local item_len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
  if item_len <= 0 then return false end

  local old_cnt = reaper.GetTakeNumStretchMarkers(take)
  if old_cnt > 0 then
    reaper.DeleteTakeStretchMarkers(take, 0, old_cnt)
  end

  local probe_t = math.min(1.0, item_len * 0.5)
  local p_idx = reaper.SetTakeStretchMarker(take, -1, probe_t)
  local _, _, p_src = reaper.GetTakeStretchMarker(take, p_idx)
  reaper.DeleteTakeStretchMarkers(take, 0, 1)
  local src_zero_offset = p_src - (item_pos + probe_t)

  for _, pair in ipairs(rows) do
    local rel_dst = pair[1] - item_pos
    if rel_dst > 0.02 and rel_dst < (item_len - 0.02) then
      reaper.SetTakeStretchMarker(take, -1, rel_dst, pair[2] + src_zero_offset)
    end
  end
  return true
end

local function get_manifest_path()
  local tmp_manifest = "/tmp/fwdbias_stretch_manifest.tsv"
  local f = io.open(tmp_manifest, "r")
  if f then
    f:close()
    return tmp_manifest
  end
  local env_tmp = os.getenv("TMPDIR") or os.getenv("TEMP") or os.getenv("TMP")
  if env_tmp and env_tmp ~= "" then
    env_tmp = env_tmp:gsub("[/\\]+$", "")
    return env_tmp .. "/fwdbias_stretch_manifest.tsv"
  end
  return tmp_manifest
end

local MANIFEST = get_manifest_path()
local mf = io.open(MANIFEST, "r")
if mf then
  local jobs = {}
  for line in mf:lines() do
    local tidx, tsv = line:match("^(%d+)\t(.+)$")
    if tidx and tsv then
      jobs[#jobs + 1] = { tonumber(tidx), tsv }
    end
  end
  mf:close()
  os.remove(MANIFEST)

  if #jobs == 0 then return end
  reaper.Undo_BeginBlock()
  local applied = 0
  for _, job in ipairs(jobs) do
    local tr = reaper.GetTrack(0, job[1])
    local rows = load_tsv(job[2])
    if tr and rows and #rows >= 2 then
      local n_items = reaper.CountTrackMediaItems(tr)
      for ii = 0, n_items - 1 do
        if apply_rows_to_item(reaper.GetTrackMediaItem(tr, ii), rows) then
          applied = applied + 1
        end
      end
    end
  end
  reaper.UpdateArrange()
  reaper.Undo_EndBlock("FWDBIAS: Apply Batch Stretch Manifest (" .. applied .. " item(s))", -1)
  return
end

-- Interactive fallback for human invocation in REAPER
local ok, tsv_path = reaper.GetUserFileNameForRead("", "Select Stretch Markers TSV (dst_sec\\tsrc_sec)", ".tsv")
if not ok or tsv_path == "" then return end

local rows = load_tsv(tsv_path)
if not rows or #rows < 2 then
  reaper.ShowMessageBox("Could not load >=2 markers from TSV: " .. tsv_path, "FWDBIAS Stretch", 0)
  return
end

local sel_cnt = reaper.CountSelectedMediaItems(0)
if sel_cnt == 0 then
  reaper.ShowMessageBox("Select one or more audio items first.", "FWDBIAS Stretch", 0)
  return
end

reaper.Undo_BeginBlock()
local applied_items = 0
for i = 0, sel_cnt - 1 do
  if apply_rows_to_item(reaper.GetSelectedMediaItem(0, i), rows) then
    applied_items = applied_items + 1
  end
end
reaper.UpdateArrange()
reaper.Undo_EndBlock("FWDBIAS: Apply Stretch TSV to " .. applied_items .. " item(s)", -1)
