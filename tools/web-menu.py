"""Build the browser's Settings pages from the port's PC layout, not player files."""
from pathlib import Path
import sys


def browser_menu(pc):
    # Keep the original groups, artwork, Apply/Cancel buttons, key bindings,
    # game options and volume sliders. The desktop video settings require a
    # driver restart, and Web Audio has neither a Miles driver nor a bit depth.
    def section(start, end):
        return pc[pc.index('// ' + start):pc.index('// ' + end)]

    # Keep browser widgets explicit rather than patching individual coordinates
    # or relying on the desktop list's latched r_mode behavior.
    def label(name, title, y):
        return f'''
resource
Label
{{
    name "{name}Txt"
    title "{title}"
    rect 68 {y} 220 24
    fgcolor 0.199 0.043 0.043 1
    bgcolor 0 0 0 0
    borderstyle NONE
    groupid group_video
    font asrafel
    fontjustify left center
}}
'''

    def setting(name, y, order, choices):
        items = '\n'.join(f'    additem {key} "{value}"' for key, value in choices)
        return label(name, name, y) + f'''
resource
List
{{
    name Default
    rect 88 {y + 22} 200 20
    fgcolor 0.199 0.043 0.043 1
    bgcolor 0 0 0 0
    borderstyle NONE
    groupid group_video
    font asrafel
    fontjustify center top
    highlighttextwidget "{name}Txt"
    ordernumber {order}
    linkcvar "ui_web{name}"
{items}
}}
'''

    video = setting('Graphics', 110, 8, enumerate(['Original', 'Enhanced', 'Side-by-Side']))
    video += setting('Resolution', 184, 9, enumerate([
        'Auto', '960 x 540', '1280 x 720', '1600 x 900', '1920 x 1080'], -1))
    video += label('FullHint', 'Fullscreen: Alt + Enter', 282)
    layout = (pc[:pc.index('// RESOLUTION')] + video + section('AUDIO GROUP', 'SOUND DRIVER')
              + section('MUSIC VOLUME', 'SPEAKER TYPE') + pc[pc.index('// GAME OPTIONS GROUP'):])
    layout = layout.replace('widgetcommand TitleBar activategroup group_video',
                            'web_video; widgetcommand TitleBar activategroup group_video')
    layout = layout.replace('ui_setcvars group_video;', 'web_video apply; ui_setcvars group_video;')
    # The browser console is enabled, unlike a stock PC install.
    return layout.replace('ui_restorecvars group_game; toggleconsole;', 'ui_restorecvars group_game;')


if __name__ == '__main__':
    source, target = map(Path, sys.argv[1:])
    target.write_text(browser_menu(source.read_text(encoding='latin-1')), encoding='latin-1')
