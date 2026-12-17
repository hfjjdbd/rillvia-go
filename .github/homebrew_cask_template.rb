cask "rillviago" do
  version "VERSION"

  on_macos do
    arch arm: "arm64", intel: "amd64"

    sha256 arm:   "ARM_SHA256",
           intel: "AMD_SHA256"

    url "https://github.com/chen08209/FlClash/releases/download/v#{version}/RillviaGo-#{version}-macos-#{arch}.dmg"
  end

  name "Rillvia Go"
  desc "Multi-platform proxy client based on ClashMeta"
  homepage "https://github.com/chen08209/FlClash"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on :macos

  app "RillviaGo.app"

  postflight_steps do
    run "/usr/bin/xattr",
        args:           ["-rd", "com.apple.quarantine", "{{appdir}}/RillviaGo.app"],
        writable_paths: ["RillviaGo.app"],
        writable_base:  :appdir
  end

  uninstall quit: "dev.rillvia.go"

  zap trash: [
    "~/Library/Application Support/dev.rillvia.go",
    "~/Library/Caches/dev.rillvia.go",
    "~/Library/Preferences/dev.rillvia.go.plist",
    "~/Library/Saved Application State/dev.rillvia.go.savedState",
  ]
end
