# SPDX-License-Identifier: Apache-2.0
# Draws a GDSII file: python3 render.py <gds> <layer properties> <png>
import sys

import klayout.lay as lay

gds, lyp, png = sys.argv[1:4]
view = lay.LayoutView()
view.set_config("background-color", "#000000")
view.set_config("text-visible", "false")
view.set_config("grid-show-ruler", "false")
view.load_layout(gds, True)
view.load_layer_props(lyp)
view.max_hier()
view.zoom_fit()
view.save_image(png, 3000, 3000)
