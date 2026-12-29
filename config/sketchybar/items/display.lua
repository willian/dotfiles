local sbar = require("sketchybar")
local colors = require("colors")

sbar.add("item", "display", {
	position = "right",
	icon = { string = "󰍹", color = colors.item_bg, padding_left = 16, padding_right = 16 },
	label = { drawing = false },
	background = { color = colors.white_alpha },
	padding_right = 8,
	click_script = "open x-apple.systempreferences:com.apple.Displays-Settings.extension",
})

-- ponytail: AeroSpace 0.22+ keeps stale monitor geometry after display changes
-- (nikitabobko/AeroSpace#2405); restarting it re-reads the screens. Drop once fixed upstream.
-- The layout it saves on quit holds that stale geometry, and restoring it crashes 0.23,
-- so delete it and start fresh.
local generation = 0
sbar.add("item", "aerospace_restarter", { drawing = false }):subscribe("display_change", function()
	generation = generation + 1
	local mine = generation
	sbar.delay(2, function()
		if mine ~= generation then
			return
		end
		sbar.exec(
			"osascript -e 'quit app \"AeroSpace\"'; while pgrep -xq AeroSpace; do sleep 0.2; done; rm -f /tmp/bobko.aerospace-$USER.world.json; open -a AeroSpace"
		)
	end)
end)
