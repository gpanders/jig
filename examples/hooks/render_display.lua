-- Example render_display hook: converts SVG, HTML, and non-PNG raster images
-- into PNG so terminal UIs with Kitty graphics can render them inline.
--
-- Load from init.lua:
--   dofile(jig.fs.path.join(jig.paths.config, "hooks/render_display.lua"))

local chrome_bin
local chrome_checked = false

local function accepts_png(accept)
  for _, pattern in ipairs(accept or {}) do
    if pattern == "image/png" or pattern == "image/*" then return true end
  end
  return false
end

local function find_chrome()
  if chrome_checked then return chrome_bin end
  chrome_checked = true
  local candidates = {
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    "google-chrome",
    "chromium",
    "chromium-browser",
  }
  for _, bin in ipairs(candidates) do
    local res = jig.exec({ bin, "--version" }, { timeout = 2 })
    if res and res.ok then
      chrome_bin = bin
      return chrome_bin
    end
  end
  return nil
end

local function file_url(path)
  local encoded = path:gsub("([^%w%-%._~/])", function(ch)
    return string.format("%%%02X", string.byte(ch))
  end)
  return "file://" .. encoded
end

local function with_temp_dir(fn)
  local dir = jig.fs.tempdir("jig-render-")
  if not dir then return nil end
  local ok, result = pcall(fn, dir)
  jig.fs.remove(dir, { recursive = true })
  if not ok then return nil end
  return result
end

local function render_svg(src, out)
  local res = jig.exec({ "resvg", "--width", "1200", src, out }, { timeout = 8 })
  if res and res.ok then return true end
  res = jig.exec({ "rsvg-convert", "-w", "1200", "-o", out, src }, { timeout = 8 })
  return res ~= nil and res.ok
end

local function render_html(src, out)
  local chrome = find_chrome()
  if not chrome then return false end
  local res = jig.exec({
    chrome,
    "--headless=new",
    "--disable-gpu",
    "--hide-scrollbars",
    "--window-size=1200,800",
    "--screenshot=" .. out,
    file_url(src),
  }, { timeout = 8 })
  return res ~= nil and res.ok
end

local function render_raster(src, out)
  if jig.platform.os == "macos" then
    local res = jig.exec({ "sips", "-s", "format", "png", src, "--out", out }, { timeout = 8 })
    if res and res.ok then return true end
  end
  local res = jig.exec({ "magick", src, out }, { timeout = 8 })
  return res ~= nil and res.ok
end

jig.on("render_display", function(_, event)
  if event.result ~= nil then return end
  if not accepts_png(event.accept) then return end
  if event.mime == "image/png" then return end
  if not event.path or event.path == "" then return end

  local bytes = with_temp_dir(function(dir)
    local out = jig.fs.path.join(dir, "out.png")
    local ok = false
    if event.mime == "image/svg+xml" then
      ok = render_svg(event.path, out) or render_html(event.path, out)
    elseif event.mime == "text/html" then
      ok = render_html(event.path, out)
    elseif event.mime == "image/jpeg" or event.mime == "image/webp" or event.mime == "image/gif" then
      ok = render_raster(event.path, out)
    end
    if not ok then return nil end
    return jig.fs.read(out)
  end)

  if bytes and #bytes > 0 then
    event.result = { mime = "image/png", data = bytes }
  end
end)
