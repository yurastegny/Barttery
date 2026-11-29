cask "barttery" do
  version "1.3.0"
  sha256 "f84647db5234573a15a68f29ab338fb08113f78d112ff2c2da1c46b20d4da63c"

  url "https://github.com/yurastegny/barttery/releases/download/v#{version}/Barttery-#{version}.dmg"
  name "Barttery"
  desc "Battery levels for your devices in the menu bar"
  homepage "https://github.com/yurastegny/barttery"

  depends_on arch: :arm64
  depends_on macos: :ventura

  app "Barttery.app"
end
