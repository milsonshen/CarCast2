import io
import plistlib

p = r"D:\workspace\CarCast2\ios\CarCast2\App\Info.plist"
s = io.open(p, encoding="utf-8").read()
s = s.replace("<string>2.3.7</string>", "<string>2.4.0</string>")
s = s.replace(
    "<key>CFBundleVersion</key>\n\t<string>9</string>",
    "<key>CFBundleVersion</key>\n\t<string>10</string>",
)
io.open(p, "w", encoding="utf-8", newline="").write(s)
d = plistlib.load(open(p, "rb"))
print(d["CFBundleShortVersionString"], d["CFBundleVersion"])
