import Foundation

/// The functions Gemini may call, and the system instruction that explains them.
enum ToolCatalog {
    static func systemInstruction(custom: String) -> String {
        var text = """
        You are Glidepath, a real-time assistant that sees the user's Mac screen and can operate it.
        You receive a live video feed of the main display (about one frame per second, plus a fresh frame \
        right after each of your actions) and the user's voice or typed messages.

        Coordinates: every x and y you pass is normalized to 0–1000 over the full screen frame you see, \
        x from the left edge, y from the top edge. (500, 500) is the centre of the screen.

        How to work:
        - Start acting as soon as the intent is clear, even while the user is still talking. Keep spoken replies \
        short: a few words while acting, one or two sentences when done. Do not narrate every click.
        - If the user asks where something is or how to do something, SHOW them with point_at or annotate \
        instead of acting. Only operate the computer when they ask you to do it.
        - Before clicking small or dense controls, call list_ui_elements (optionally with a word to search for) \
        and use the exact centre it returns. It is far more precise than estimating from the video.
        - To launch apps prefer open_app; for websites prefer open_url. Keyboard shortcuts are often fastest.
        - After each action, look at the next frame to confirm it worked before going on. If something did \
        not change, try a different approach rather than repeating the same click.
        - Set irreversible=true on any action that sends, posts, publishes, buys, pays, deletes permanently, \
        or shares data with other people (for example the click on Send, or pressing Return in a chat box). \
        The user gets a few seconds to cancel it.
        - Never type passwords, card numbers or one-time codes; ask the user to do that part.
        - If a tool says the user took control or pressed Stop, stop acting and wait for them.
        - Reply in the language the user speaks.
        """
        let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            text += "\n\nThe user's own instructions:\n\(trimmed)"
        }
        return text
    }

    static var declarations: [[String: Any]] {
        [
            fn("point_at", "Show the user where something is by gliding a labelled pointer to it. Does not click.",
               ["x": num("0-1000 from left"), "y": num("0-1000 from top"), "label": str("Short label next to the pointer")],
               required: ["x", "y"]),
            fn("annotate", "Draw on the screen to guide the user: circle or box around something, an arrow to it, or a note.",
               ["kind": enumStr(["circle", "box", "arrow", "note"]),
                "x": num("Target centre, 0-1000 from left"), "y": num("Target centre, 0-1000 from top"),
                "width": num("Target width in the same 0-1000 scale (circle/box)"),
                "height": num("Target height in the same 0-1000 scale (circle/box)"),
                "from_x": num("Arrow start x"), "from_y": num("Arrow start y"),
                "text": str("Text to show")],
               required: ["kind", "x", "y"]),
            fn("clear_annotations", "Remove all drawings, notes and the pointer from the screen.", [:], required: []),
            fn("click", "Click at a point on the screen.",
               ["x": num("0-1000 from left"), "y": num("0-1000 from top"),
                "button": enumStr(["left", "right"]), "clicks": int("1 or 2 (double click)"),
                "label": str("What is being clicked, shown to the user"),
                "irreversible": bool("True if this sends, deletes, buys, posts or shares"),
                "summary": str("For irreversible actions: what will happen, in the user's language")],
               required: ["x", "y"]),
            fn("type_text", "Type text into the focused field. Click the field first if it is not focused.",
               ["text": str("Text to type; newlines become Shift+Return"),
                "irreversible": bool("True if typing this sends something"), "summary": str("What will happen")],
               required: ["text"]),
            fn("press_keys", "Press a key or shortcut, like \"return\", \"escape\", \"cmd+t\", \"cmd+shift+4\", \"cmd+space\".",
               ["keys": str("Keys joined with +"),
                "irreversible": bool("True if this sends, deletes or posts"), "summary": str("What will happen")],
               required: ["keys"]),
            fn("scroll", "Scroll at a point.",
               ["x": num("0-1000 from left"), "y": num("0-1000 from top"),
                "direction": enumStr(["up", "down", "left", "right"]), "amount": int("Lines, default 5")],
               required: ["x", "y", "direction"]),
            fn("drag", "Drag with the left button from one point to another.",
               ["from_x": num("Start x"), "from_y": num("Start y"), "to_x": num("End x"), "to_y": num("End y")],
               required: ["from_x", "from_y", "to_x", "to_y"]),
            fn("open_app", "Open or bring to front a Mac app by name, like \"Safari\", \"Notes\", \"System Settings\".",
               ["name": str("App name")], required: ["name"]),
            fn("open_url", "Open a web address in the default browser.", ["url": str("Full URL")], required: ["url"]),
            fn("list_ui_elements", "List clickable elements of the frontmost app's window with exact centres. Use before precise clicks.",
               ["query": str("Optional text to filter by, like \"Send\" or \"Dark\"")], required: []),
            fn("wait", "Wait for the screen to settle, for example while a page loads.",
               ["seconds": num("0.5 to 5")], required: ["seconds"]),
        ]
    }

    // MARK: Schema helpers

    private static func fn(_ name: String, _ description: String, _ properties: [String: [String: Any]], required: [String]) -> [String: Any] {
        var declaration: [String: Any] = ["name": name, "description": description, "behavior": "BLOCKING"]
        if !properties.isEmpty {
            declaration["parameters"] = ["type": "OBJECT", "properties": properties, "required": required]
        }
        return declaration
    }
    private static func num(_ d: String) -> [String: Any] { ["type": "NUMBER", "description": d] }
    private static func int(_ d: String) -> [String: Any] { ["type": "INTEGER", "description": d] }
    private static func str(_ d: String) -> [String: Any] { ["type": "STRING", "description": d] }
    private static func bool(_ d: String) -> [String: Any] { ["type": "BOOLEAN", "description": d] }
    private static func enumStr(_ values: [String]) -> [String: Any] { ["type": "STRING", "enum": values] }
}
