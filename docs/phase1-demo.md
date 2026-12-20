# Phase 1 headless Settings demo

Run `swift build` and `python3 scripts/phase1-demo.py` from the repository root. The script starts `leansim mcp` and uses only its stdio tools for simulator operations. It checks for General, About and Keyboard after the tap, then verifies that the saved PNG matches the returned image byte for byte.

Requests and responses are shown in order. The tool list is reduced to names, trees to their first 40 nonempty AXLabel values, and image data to dimensions, size and SHA-256.

```text
→ {"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"phase1-demo","version":"1"}},"id":1}
← {"id":1,"jsonrpc":"2.0","result":{"capabilities":{"tools":{}},"protocolVersion":"2025-11-25","serverInfo":{"name":"leansim","version":"0.1.0"}}}
→ {"jsonrpc":"2.0","method":"notifications/initialized","params":{}}
→ {"jsonrpc":"2.0","method":"tools/list","params":{},"id":2}
← {"id":2,"tools":["list_devices","create_lean_device","clone","boot","shutdown","erase","delete","memory","install_app","launch","terminate","uninstall","open_url","logs","screenshot","ui_tree","wait_for","tap","swipe","type","button"]}
→ {"jsonrpc":"2.0","method":"tools/call","params":{"name":"create_lean_device","arguments":{"device":"leansim-test-eceb64cf-8eec-4f4e-897e-adae8c1eb77b","model":"iPhone 18 Pro","runtime":"com.apple.CoreSimulator.SimRuntime.iOS-27-2","profile":"stock"}},"id":3}
← {"id":3,"jsonrpc":"2.0","result":{"content":[{"text":"D3E102B0-819A-4FB2-8F66-31DBF5E29810","type":"text"}],"isError":false}}
→ {"jsonrpc":"2.0","method":"tools/call","params":{"name":"boot","arguments":{"device":"D3E102B0-819A-4FB2-8F66-31DBF5E29810"}},"id":4}
← {"id":4,"jsonrpc":"2.0","result":{"content":[{"text":"boot succeeded on D3E102B0-819A-4FB2-8F66-31DBF5E29810","type":"text"}],"isError":false}}
→ {"jsonrpc":"2.0","method":"tools/call","params":{"name":"launch","arguments":{"device":"D3E102B0-819A-4FB2-8F66-31DBF5E29810","bundle":"com.apple.Preferences","args":["-AppleLanguages","(en)"]}},"id":5}
← {"id":5,"jsonrpc":"2.0","result":{"content":[{"text":"com.apple.Preferences: 8912","type":"text"}],"isError":false}}
→ {"jsonrpc":"2.0","method":"tools/call","params":{"name":"wait_for","arguments":{"device":"D3E102B0-819A-4FB2-8F66-31DBF5E29810","text":"General","timeout":60}},"id":6}
← {"id":6,"jsonrpc":"2.0","result":{"content":[{"text":"wait_for succeeded on D3E102B0-819A-4FB2-8F66-31DBF5E29810","type":"text"}],"isError":false}}
→ {"jsonrpc":"2.0","method":"tools/call","params":{"name":"ui_tree","arguments":{"device":"D3E102B0-819A-4FB2-8F66-31DBF5E29810"}},"id":7}
← {"id":7,"AXLabel":["Settings","Settings","Apple Account, Sign in to access your iCloud data, the App Store, Apple services, and more.","apple.id","Apple Account","Sign in to access your iCloud data, the App Store, Apple services, and more.","Optimizing Search and Siri","Optimizing Search and Siri","General","General","Accessibility","Accessibility","Action Button","Action Button","Appearance","Appearance","Camera","Camera","Home Screen & App Library","Home Screen & App Library","Search","Search","Siri","Siri","StandBy","StandBy","Vertical scroll bar, 2 pages","Vertical scroll bar, 2 pages","Toolbar","Search","Dictate","Search","Dictate","Toolbar"]}
→ {"jsonrpc":"2.0","method":"tools/call","params":{"name":"tap","arguments":{"device":"D3E102B0-819A-4FB2-8F66-31DBF5E29810","label":"General"}},"id":8}
← {"id":8,"jsonrpc":"2.0","result":{"content":[{"text":"tap succeeded on D3E102B0-819A-4FB2-8F66-31DBF5E29810","type":"text"}],"isError":false}}
→ {"jsonrpc":"2.0","method":"tools/call","params":{"name":"wait_for","arguments":{"device":"D3E102B0-819A-4FB2-8F66-31DBF5E29810","id":"com.apple.settings.general.about","timeout":15}},"id":9}
← {"id":9,"jsonrpc":"2.0","result":{"content":[{"text":"wait_for succeeded on D3E102B0-819A-4FB2-8F66-31DBF5E29810","type":"text"}],"isError":false}}
→ {"jsonrpc":"2.0","method":"tools/call","params":{"name":"ui_tree","arguments":{"device":"D3E102B0-819A-4FB2-8F66-31DBF5E29810"}},"id":10}
← {"id":10,"AXLabel":["Settings","Settings","General","General","General","Manage your overall setup and preferences for iPhone, such as software updates, device language, CarPlay, AirDrop, and more.","About","About","Screen Capture","Screen Capture","AutoFill & Passwords","AutoFill & Passwords","Dictionary","Dictionary","Fonts","Fonts","Keyboard","Keyboard","Language & Region","Language & Region","Trackpad","Trackpad","Vertical scroll bar, 2 pages","Vertical scroll bar, 2 pages","Toolbar","Toolbar"]}
→ {"jsonrpc":"2.0","method":"tools/call","params":{"name":"screenshot","arguments":{"device":"D3E102B0-819A-4FB2-8F66-31DBF5E29810","scale":0.5,"path":".build/phase1-demo.png"}},"id":11}
← {"id":11,"type":"image","mimeType":"image/png","pixels":[603,1311],"bytes":135385,"sha256":"63e9b80aa4e2cc40cc35f045065a1b72d59ba1cfa5eb0d5f15344b11ef593c44"}
→ {"jsonrpc":"2.0","method":"tools/call","params":{"name":"shutdown","arguments":{"device":"D3E102B0-819A-4FB2-8F66-31DBF5E29810"}},"id":12}
← {"id":12,"jsonrpc":"2.0","result":{"content":[{"text":"shutdown succeeded on D3E102B0-819A-4FB2-8F66-31DBF5E29810","type":"text"}],"isError":false}}
→ {"jsonrpc":"2.0","method":"tools/call","params":{"name":"delete","arguments":{"device":"D3E102B0-819A-4FB2-8F66-31DBF5E29810"}},"id":13}
← {"id":13,"jsonrpc":"2.0","result":{"content":[{"text":"delete succeeded on D3E102B0-819A-4FB2-8F66-31DBF5E29810","type":"text"}],"isError":false}}
```
