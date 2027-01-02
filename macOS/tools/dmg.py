"""Finder layout for the single Apple Silicon release image."""

from pathlib import Path

app = Path(defines["app"])
files = [str(app)]
symlinks = {"Applications": "/Applications"}
icon = str(app / "Contents/Resources/VeyKite.icns")
background = defines["background"]
format = "UDZO"
default_view = "icon-view"
window_rect = ((120, 120), (600, 340))
icon_locations = {app.name: (145, 173), "Applications": (455, 173)}
icon_size = 112
text_size = 14
# Hiding the extension would write FinderInfo to the already signed bundle.
# Leave the display of .app to the user's Finder preferences.
arrange_by = None
show_toolbar = False
show_sidebar = False
show_status_bar = False
show_pathbar = False
