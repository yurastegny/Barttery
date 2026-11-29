cask "barttery" do
  version "1.3.0"
  sha256 "d1f74c8bd5d33197234ff3c08299d2f684085a3f5ed1a05be718d23f1dad3048"

  url "https://github.com/yurastegny/barttery/releases/download/v#{version}/Barttery-#{version}.dmg"
  name "Barttery"
  desc "Battery levels for your devices in the menu bar"
  homepage "https://github.com/yurastegny/barttery"

  depends_on arch: :arm64
  depends_on macos: :ventura

  app "Barttery.app"
end
