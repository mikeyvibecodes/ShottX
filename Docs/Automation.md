# Automate Shottx with URL commands

URL commands are off by default. Open Shottx, go to **Settings → Advanced → Automation** and turn on **Allow commands from shottx:// links**. Other apps and websites can now request captures. Use links you trust and turn this setting off when you no longer need it.

Start with `shottx://settings` to check that your launcher reaches Shottx without taking a screenshot. For captures, grant Shottx Screen Recording access if prompted. Automatic scrolling also needs Accessibility access.

## Three launcher recipes

### Copy a selection with Raycast

1. Run [Create Quicklink](https://manual.raycast.com/quicklinks) in Raycast.
2. Paste `shottx://grab/area?then=copy` into **Link**, name it **Copy Screen Area** and choose Shottx under **Open With**.
3. Save the Quicklink. Run **Copy Screen Area** from Raycast and drag over the region. Paste the image with ⌘V.

### Pin a window with Alfred

1. Create a blank workflow. Add a [Keyword input](https://www.alfredapp.com/help/workflows/inputs/keyword/) with the keyword `sxpin` and **No Argument**.
2. Connect it to an [Open URL action](https://www.alfredapp.com/help/workflows/actions/open-url/). Set the URL to `shottx://grab/window?then=pin` and check that **Open With** shows Shottx.
3. Type `sxpin` in Alfred, press Return and select the window to keep its snapshot on screen.

### Capture a menu with Shortcuts

1. In Shortcuts on Mac, create a shortcut named **Capture Menu**.
2. Add a **URL** action containing `shottx://grab/delayed=5?then=copy,edit`. Pass its output to [Open URLs](https://support.apple.com/en-euro/guide/shortcuts-mac/apd621a1ad7a/mac).
3. Run the shortcut and open the menu within five seconds. Shottx copies the screenshot and opens it for editing. The shortcut can finish before the capture does, so put the desired actions in the URL.

## Command reference

For workflows based on the [Shottr URL reference](https://shottr.cc/kb/urlschemes/), use the `shottx://` scheme. Shottx also provides active-window capture, manual scrolling and library access.

| Capture URL | Result |
| --- | --- |
| `shottx://grab/fullscreen` | Capture the screen |
| `shottx://grab/area` | Select a region |
| `shottx://grab/repeat` | Reuse the last region |
| `shottx://grab/window` | Select a window |
| `shottx://grab/active` | Capture the active window |
| `shottx://grab/scrolling` | Scroll down automatically |
| `shottx://grab/scrolling/reverse` | Scroll up automatically |
| `shottx://grab/scrolling/manual` | Capture while you scroll |
| `shottx://grab/delayed` | Wait three seconds before capturing |
| `shottx://grab/delayed=10` | Wait ten seconds. Use an integer from 1 to 60 |
| `shottx://grab/append` | Add a capture to the current image |

The Reverse Scroll preference swaps the up and down directions. Append opens the combined image for editing by default. Its follow-up actions use the combined image. Cancel a countdown with its Cancel button or the delayed capture shortcut.

Only `grab` commands accept `?then=`. For other captures, omit the query to use your usual capture settings. For a single capture, specify one or more of `copy`, `save`, `edit`, `pin` and `thumbnail` in a comma-separated list without spaces or duplicates. For example, `shottx://grab/fullscreen?then=save,pin` saves the screenshot and pins it. Launchers may encode commas as `%2C`.

| Other URL | Result |
| --- | --- |
| `shottx://show` | Show Shottx |
| `shottx://ocr` | Start text recognition |
| `shottx://load/clipboard` | Open the clipboard image |
| `shottx://load/file` | Show the file picker so you can choose an image |
| `shottx://library` | Show the library |
| `shottx://settings` | Open settings |

Shottx rejects the entire command if it contains an unknown action, extra parameter, file path, credentials, port or fragment. URLs are limited to 256 bytes. Links cannot upload images or choose files on your behalf.
