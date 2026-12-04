# Screen Recorder (macOS menu bar app)

স্ক্রিন + মাইকের ভয়েস রেকর্ড করার ছোট মেনুবার অ্যাপ। macOS 13 বা নতুন দরকার।

## ব্যবহার
- মেনুবারের ◉ আইকনে **বাঁ-ক্লিক** = রেকর্ডিং শুরু/বন্ধ। **ডান-ক্লিক** = মেনু।
- যেকোনো জায়গা থেকে শুরু/বন্ধ: **⌥⌘R** (Option + Command + R)।
- ফাইল সেভ হয়: Movies/ScreenRecorder (MP4)। বন্ধ করলে ফাইলটি Finder-এ দেখায়।
- মেনু থেকে YouTube/Facebook আপলোড পেজ খুললে ফাইলটি ড্র্যাগ-ড্রপ করুন।

## অ্যাপ বানানো (GitHub Actions)
1. এই ফোল্ডারের সব কিছু GitHub রিপোজিটরিতে (main ব্রাঞ্চ) আপলোড করুন।
2. রিপোর **Actions** ট্যাবে "Build Mac app" শেষ হওয়া পর্যন্ত অপেক্ষা করুন।
3. শেষ হলে রান খুলে নিচের **Artifacts** থেকে `ScreenRecorder-mac` ডাউনলোড করুন।
4. unzip করে `ScreenRecorder.zip` আবার unzip করুন, `ScreenRecorder.app` Applications-এ রাখুন।
5. প্রথমবার: অ্যাপে ডান-ক্লিক > Open > Open। না খুললে Terminal-এ:
   `xattr -cr /Applications/ScreenRecorder.app`
6. প্রথম রেকর্ডিংয়ে Screen Recording ও Microphone অনুমতি দিন (System Settings > Privacy & Security), তারপর অ্যাপ বন্ধ করে আবার খুলুন।
