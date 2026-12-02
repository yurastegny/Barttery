cask "barttery" do
  version "1.3.1"
  sha256 "e7091d591f8b40efe3d41a41b0b8521da14d383479842f4b7cbfa2c89a5580bd"

  url "https://github.com/yurastegny/barttery/releases/download/v#{version}/Barttery-#{version}.dmg"
  name "Barttery"
  desc "Battery levels for your devices in the menu bar"
  homepage "https://github.com/yurastegny/barttery"

  depends_on arch: :arm64
  depends_on macos: :ventura

  app "Barttery.app"
end
