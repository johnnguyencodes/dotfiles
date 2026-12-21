-- Photo previews for the hydrogen-app-metafield-editor repo's content files.
--
--   * hover  : cursor on a photo handle / source / local path -> small float
--   * pin    : <leader>ip toggles a side panel that follows the current photo
--   * qlook  : <leader>iq opens the full-size photo in macOS Quick Look
--
-- Rendering is delegated to snacks.nvim's image support (kitty graphics
-- protocol: WezTerm, also through tmux with allow-passthrough). Everything
-- is scoped to `<editor repo>/content/**.md`, where "editor repo" is any
-- directory holding `.sync/state.json`, so it never fires in other markdown.
--
-- Photo files look like content/photos/<year>/<handle>.md with frontmatter
--   handle: photo-2024-08-11-001
--   source: https://cdn.shopify.com/.../name.webp?v=1756609570
-- There is no local path in them. Local images (media/{ready,done,...}) are
-- named by upload filename, not handle, so a local hit is only possible for
-- explicit paths or files named after the handle; otherwise the Shopify URL
-- (frontmatter `source`, else `.sync/state.json` entity `photo:<handle>`.file.url)
-- is used, and snacks downloads it into its own cache with curl.
local M = {}

local uv = vim.uv or vim.loop

-- Frontmatter keys whose value is a photo reference. Cursor anywhere on such a
-- line counts as "on the photo", not only when it sits on the value itself.
local REF_KEYS = { handle = true, source = true, path = true, file = true, image = true, src = true, local_path = true }
local LOCAL_DIRS = { "media/ready", "media/done", "media/thumbs", "media/inbox", "media" }
local IMG_EXT = { png = 1, jpg = 1, jpeg = 1, gif = 1, webp = 1, tiff = 1, heic = 1, avif = 1, bmp = 1 }

local state = { float = nil, pin = nil, last_float_src = nil }
M._state = state -- exposed for the headless test only

-- ---------------------------------------------------------------------------
-- Resolver (pure functions; no UI) -- exposed on M for the headless test.
-- ---------------------------------------------------------------------------

--- Editor repo root for a file, only when the file is inside its content/ dir.
---@param file string
---@return string? root
function M.repo_root(file)
  if file == "" then
    return nil
  end
  local root = vim.fs.root(file, ".sync")
  if not root or vim.fn.filereadable(root .. "/.sync/state.json") == 0 then
    return nil
  end
  if not vim.startswith(vim.fs.normalize(file), root .. "/content/") then
    return nil
  end
  return root
end

-- state.json is ~1k entities; re-parse only when its mtime changes.
local state_cache = {}
---@return table entities
local function load_state(root)
  local path = root .. "/.sync/state.json"
  local stat = uv.fs_stat(path)
  local c = state_cache[path]
  if c and stat and c.mtime == stat.mtime.sec .. "." .. stat.mtime.nsec then
    return c.entities
  end
  local entities = {}
  local ok, lines = pcall(vim.fn.readfile, path)
  if ok then
    local ok2, data = pcall(vim.json.decode, table.concat(lines, "\n"))
    if ok2 and type(data) == "table" and type(data.entities) == "table" then
      entities = data.entities
    end
  end
  state_cache[path] = { mtime = stat and (stat.mtime.sec .. "." .. stat.mtime.nsec) or "", entities = entities }
  return entities
end

--- Parse `key: value` pairs from the leading `---` frontmatter block.
---@param lines string[]
---@return table<string,string> fm, integer last_line (0 when there is none)
function M.parse_frontmatter(lines)
  local fm, last = {}, 0
  if lines[1] ~= "---" then
    return fm, 0
  end
  for i = 2, #lines do
    if lines[i] == "---" then
      return fm, i
    end
    local k, v = lines[i]:match("^([%w_]+):%s*(.-)%s*$")
    if k then
      fm[k] = v:gsub("^[\"']", ""):gsub("[\"']$", "")
    end
  end
  return {}, 0 -- never closed: not frontmatter
end

local function first_existing(candidates)
  for _, p in ipairs(candidates) do
    if vim.fn.filereadable(p) == 1 then
      return vim.fs.normalize(p)
    end
  end
end

--- Local file for a path-ish reference: as given, relative to the md file,
--- relative to the repo root, or inside media/*.
function M.find_local_path(root, md_dir, ref)
  ref = vim.fn.expand(ref)
  local c = { ref, md_dir .. "/" .. ref, root .. "/" .. ref }
  for _, d in ipairs(LOCAL_DIRS) do
    c[#c + 1] = root .. "/" .. d .. "/" .. vim.fs.basename(ref)
  end
  return first_existing(c)
end

--- Local file named after a handle (any image extension), if one exists.
local function find_local_handle(root, handle)
  for _, d in ipairs(LOCAL_DIRS) do
    for ext in pairs(IMG_EXT) do
      local p = ("%s/%s/%s.%s"):format(root, d, handle, ext)
      if vim.fn.filereadable(p) == 1 then
        return p
      end
    end
  end
end

--- Resolve a reference string to an image source. Local file first, then CDN.
---@param root string editor repo root
---@param md_dir string directory of the current markdown file
---@param ref string a handle, a URL, or a path
---@param own_fm? table<string,string> frontmatter of the current file (own `source` wins over state.json)
---@return {src:string, kind:"local"|"remote", handle?:string}?
function M.resolve_ref(root, md_dir, ref, own_fm)
  ref = vim.trim(ref or "")
  if ref == "" then
    return nil
  end
  if ref:match("^https?://") then
    return { src = ref, kind = "remote" }
  end

  local handle = ref:match("^photo%-[%d%-]+$")
  if handle then
    local loc = find_local_handle(root, handle)
    if loc then
      return { src = loc, kind = "local", handle = handle }
    end
    if own_fm and own_fm.handle == handle and (own_fm.source or ""):match("^https?://") then
      return { src = own_fm.source, kind = "remote", handle = handle }
    end
    local ent = load_state(root)["photo:" .. handle]
    local url = ent and ent.file and ent.file.url
    if url then
      return { src = url, kind = "remote", handle = handle }
    end
    return nil
  end

  if ref:find("/", 1, true) or IMG_EXT[(ref:match("%.(%w+)$") or ""):lower()] then
    local loc = M.find_local_path(root, md_dir, ref)
    if loc and IMG_EXT[(loc:match("%.(%w+)$") or ""):lower()] then
      return { src = loc, kind = "local" }
    end
  end
  return nil
end

--- Photo under the cursor of `buf`, or nil. `row` is 1-based, `col` 0-based.
--- On a frontmatter ref line the whole line counts; elsewhere the word under
--- the cursor must itself be a handle, URL or image path.
function M.target_at(buf, row, col)
  local file = vim.api.nvim_buf_get_name(buf)
  local root = M.repo_root(file)
  if not root or vim.bo[buf].filetype ~= "markdown" then
    return nil
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local fm, fm_end = M.parse_frontmatter(lines)
  local md_dir = vim.fs.dirname(file)
  local line = lines[row] or ""

  local key, val = line:match("^([%w_]+):%s*(.-)%s*$")
  if fm_end > 0 and row < fm_end and key and REF_KEYS[key] then
    return M.resolve_ref(root, md_dir, val:gsub("^[\"']", ""):gsub("[\"']$", ""), fm)
  end

  -- Outside frontmatter ref lines: word under cursor (URL/path/handle chars).
  local s = 1
  while true do
    local a, b = line:find("[%w%-%._/:~%?=&%%]+", s)
    if not a then
      return nil
    end
    if col + 1 >= a and col + 1 <= b then
      local word = line:sub(a, b):gsub("[%.:,]+$", "")
      -- A bare word only counts if it looks like a photo ref (avoid resolving prose).
      if word:match("^https?://") or word:match("^photo%-[%d%-]+$") or word:find("/", 1, true) then
        return M.resolve_ref(root, md_dir, word, fm)
      end
      return nil
    end
    s = b + 1
  end
end

--- The file's own photo (used by the pinned panel / Quick Look as a default).
function M.own_photo(buf)
  local file = vim.api.nvim_buf_get_name(buf)
  local root = M.repo_root(file)
  if not root or vim.bo[buf].filetype ~= "markdown" then
    return nil
  end
  local fm = M.parse_frontmatter(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  return M.resolve_ref(root, vim.fs.dirname(file), fm.handle or "", fm)
    or M.resolve_ref(root, vim.fs.dirname(file), fm.source or "", fm)
end

local function current_target(buf, win)
  local pos = vim.api.nvim_win_get_cursor(win)
  return M.target_at(buf, pos[1], pos[2])
end

-- ---------------------------------------------------------------------------
-- Rendering
-- ---------------------------------------------------------------------------

--- Show `src` in `win` via a snacks image placement on a throwaway scratch
--- buffer. Returns the buffer so callers can clean it up.
local function render(win, src)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "image" -- same ft snacks' own image buffers use
  vim.api.nvim_win_set_buf(win, buf)
  for k, v in pairs(require("snacks").image.config.wo or {}) do
    pcall(vim.api.nvim_set_option_value, k, v, { win = win })
  end
  -- Placement.new (not buf.attach) so a URL with a `?v=` query is accepted:
  -- attach() checks the extension of the raw string.
  require("snacks").image.placement.new(buf, src, { auto_resize = true, conceal = true })
  return buf
end

local function supported()
  local ok, Snacks = pcall(require, "snacks")
  return ok and Snacks.image and Snacks.image.supports_terminal()
end

local function close_float()
  if state.float and vim.api.nvim_win_is_valid(state.float.win) then
    pcall(require("snacks").image.placement.clean, state.float.buf)
    vim.api.nvim_win_close(state.float.win, true)
  end
  state.float, state.last_float_src = nil, nil
end

local function open_float(src)
  local width, height = 60, 22
  local win = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, {
    relative = "cursor",
    row = 1,
    col = 2,
    width = width,
    height = height,
    style = "minimal",
    focusable = false,
    zindex = 60,
    border = "rounded",
  })
  state.float = { win = win, buf = render(win, src) }
  state.last_float_src = src
end

local function hover_update()
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  if state.float and win == state.float.win then
    return
  end
  -- The pinned panel already shows the photo; a float on top would be noise.
  local t = not (state.pin and vim.api.nvim_win_is_valid(state.pin.win)) and vim.api.nvim_get_mode().mode == "n"
      and current_target(buf, win)
    or nil
  if not t then
    return close_float()
  end
  if state.float and state.last_float_src == t.src then
    return
  end
  close_float()
  open_float(t.src)
end

-- Debounce so holding j/k across lines doesn't spawn a download per line.
local hover_timer
local function hover_schedule()
  if hover_timer then
    hover_timer:stop()
  else
    hover_timer = uv.new_timer()
  end
  hover_timer:start(
    120,
    0,
    vim.schedule_wrap(function()
      if supported() then
        pcall(hover_update)
      end
    end)
  )
end

-- Pinned panel ---------------------------------------------------------------

local function pin_show(src)
  local pin = state.pin
  if not pin or not vim.api.nvim_win_is_valid(pin.win) or pin.src == src then
    return
  end
  pcall(require("snacks").image.placement.clean, pin.buf)
  pin.buf = render(pin.win, src)
  pin.src = src
end

local function pin_close()
  if state.pin and vim.api.nvim_win_is_valid(state.pin.win) then
    pcall(require("snacks").image.placement.clean, state.pin.buf)
    vim.api.nvim_win_close(state.pin.win, true)
  end
  state.pin = nil
end

-- Follow the editing buffer: a photo under the cursor wins, otherwise the
-- file's own photo (so opening another photo file switches the panel).
local function pin_follow()
  if not state.pin then
    return
  end
  local win = vim.api.nvim_get_current_win()
  if win == state.pin.win then
    return
  end
  local buf = vim.api.nvim_win_get_buf(win)
  local t = current_target(buf, win)
  if not t and vim.api.nvim_get_current_buf() ~= state.pin.followed_buf then
    t = M.own_photo(buf)
  end
  state.pin.followed_buf = buf
  if t then
    pin_show(t.src)
  end
end

function M.toggle_pin()
  if state.pin and vim.api.nvim_win_is_valid(state.pin.win) then
    return pin_close()
  end
  if not supported() then
    return vim.notify("photo_preview: terminal doesn't support the kitty graphics protocol", vim.log.levels.WARN)
  end
  local buf, edit_win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  local t = current_target(buf, edit_win) or M.own_photo(buf)
  if not t then
    return vim.notify("photo_preview: no photo here (open a content/photos/*.md file)", vim.log.levels.INFO)
  end
  close_float()
  vim.cmd("botright vsplit")
  local win = vim.api.nvim_get_current_win()
  vim.wo[win].winfixwidth = true
  vim.api.nvim_win_set_width(win, math.max(30, math.floor(vim.o.columns * 0.4)))
  state.pin = { win = win, followed_buf = buf, src = t.src }
  state.pin.buf = render(win, t.src)
  vim.api.nvim_set_current_win(edit_win)
end

-- Quick Look -----------------------------------------------------------------

--- Open the photo full-size in macOS Quick Look, detached from Neovim.
local function quicklook(file)
  vim.system({ "qlmanage", "-p", file }, { detach = true, stdout = false, stderr = false })
end

function M.quicklook()
  if vim.fn.executable("qlmanage") == 0 then
    return vim.notify("photo_preview: qlmanage (macOS Quick Look) not found", vim.log.levels.WARN)
  end
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  local t = current_target(buf, win) or M.own_photo(buf)
  if not t then
    return vim.notify("photo_preview: no photo here", vim.log.levels.INFO)
  end
  if t.kind == "local" then
    return quicklook(t.src)
  end
  -- Quick Look needs a real file with the right extension: fetch to cache first.
  local name = t.src:gsub("%?.*", "")
  local ext = name:match("%.(%w+)$") or "webp"
  local dir = vim.fn.stdpath("cache") .. "/photo_preview"
  vim.fn.mkdir(dir, "p")
  local file = ("%s/%s.%s"):format(dir, vim.fn.sha256(t.src):sub(1, 16), ext)
  if uv.fs_stat(file) then
    return quicklook(file)
  end
  vim.notify("photo_preview: downloading for Quick Look...")
  vim.system({ "curl", "-fsSL", "-o", file, t.src }, {}, function(res)
    vim.schedule(function()
      if res.code == 0 then
        quicklook(file)
      else
        pcall(vim.fs.rm, file)
        vim.notify("photo_preview: download failed", vim.log.levels.ERROR)
      end
    end)
  end)
end

-- Setup ----------------------------------------------------------------------

function M.setup()
  local group = vim.api.nvim_create_augroup("johnnyfiive-photo-preview", { clear = true })

  -- Hover / follow handlers attach per-buffer, only inside the editor repo's content/.
  vim.api.nvim_create_autocmd({ "BufEnter", "FileType" }, {
    group = group,
    callback = function(ev)
      if vim.bo[ev.buf].filetype == "markdown" and M.repo_root(vim.api.nvim_buf_get_name(ev.buf)) then
        if not vim.b[ev.buf].photo_preview then
          vim.b[ev.buf].photo_preview = true
          vim.api.nvim_create_autocmd({ "CursorMoved", "ModeChanged" }, {
            group = group,
            buffer = ev.buf,
            callback = function()
              hover_schedule()
              vim.schedule(pin_follow)
            end,
          })
          vim.api.nvim_create_autocmd({ "BufLeave", "BufHidden" }, {
            group = group,
            buffer = ev.buf,
            callback = close_float,
          })
        end
        vim.schedule(pin_follow)
      end
    end,
  })

  -- Closing the editing windows must not leave the panel as the last window.
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function()
      vim.schedule(function()
        if state.pin and #vim.api.nvim_tabpage_list_wins(0) == 1 and vim.api.nvim_get_current_win() == state.pin.win then
          vim.cmd("quit")
        end
      end)
    end,
  })

  vim.keymap.set("n", "<leader>ip", M.toggle_pin, { desc = "Toggle pinned photo panel" })
  vim.keymap.set("n", "<leader>iq", M.quicklook, { desc = "Quick Look photo (full size)" })
  pcall(function()
    require("which-key").add({ { "<leader>i", group = "Images / photos" } })
  end)
end

return M
