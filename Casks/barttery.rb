cask "barttery" do
  version "1.3.0"
  sha256 "1eaf6e18bba89b8ef9c2ad1c67e6645a1efa1fff3cba5c6564269eb5dca491ed"

  url "https://github.com/yurastegny/barttery/releases/download/v#{version}/Barttery-#{version}.dmg"
  name "Barttery"
  desc "Battery levels for your devices in the menu bar"
  homepage "https://github.com/yurastegny/barttery"

  depends_on arch: :arm64
  depends_on macos: :ventura

  app "Barttery.app"
end
