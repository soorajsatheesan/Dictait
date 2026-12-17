"""One bounded AT-SPI lookup for the foreground application."""
import json
import sys


def probe(mode, start, size):
    import pyatspi as ax
    for app in ax.Registry.getDesktop(0):
        for window in app:
            if not window.getState().contains(ax.STATE_ACTIVE):
                continue
            if mode == "title":
                return [window.name]
            stack = [window]
            for _ in range(500):
                if not stack:
                    break
                obj = stack.pop()
                state = obj.getState()
                if state.contains(ax.STATE_FOCUSED) and state.contains(ax.STATE_EDITABLE):
                    if obj.getRole() == ax.ROLE_PASSWORD_TEXT:
                        return None
                    text = obj.queryText()
                    count = text.characterCount
                    pos = text.caretOffset - size if start < 0 else start
                    if pos < 0 or pos > count:
                        return None
                    return [[app.get_process_id(), obj.path], pos, count, text.getText(pos, min(pos + size, count))]
                stack.extend(obj[i] for i in range(min(obj.childCount, 100)))
    return None


if __name__ == "__main__":
    print(json.dumps(probe(sys.argv[1], int(sys.argv[2]), int(sys.argv[3]))))
