# Homebrew cask for the tap sapardo10/homebrew-tap (Casks/droidmount.rb).
# Install: brew install --cask sapardo10/tap/droidmount
# The release workflow writes an updated copy (version + sha256) as a build artifact
# "homebrew-cask" with tool/update_cask.sh. Copy it to the tap after each signed release.
cask "droidmount" do
  version "1.2.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://github.com/sapardo10/DroidMount/releases/download/v#{version}/DroidMount-v#{version}.zip"
  name "DroidMount"
  desc "Mount Android phones as a Finder drive over USB"
  homepage "https://github.com/sapardo10/DroidMount"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on cask: "fuse-t"
  depends_on macos: ">= :ventura"

  app "DroidMount.app"

  uninstall quit: "com.iziapps.droidmount"

  # ~/DroidMount is the mount point: rmdir removes it only when it is empty (not mounted).
  zap trash: [
        "~/Library/Caches/com.iziapps.droidmount",
        "~/Library/HTTPStorages/com.iziapps.droidmount",
        "~/Library/Logs/DroidMount",
        "~/Library/Preferences/com.iziapps.droidmount.plist",
        "~/Library/Preferences/com.local.droidmount.plist",
      ],
      rmdir: "~/DroidMount"
end
