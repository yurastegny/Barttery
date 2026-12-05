cask "barttery" do
  version "1.3.3"
  sha256 "1b627b1d765c856d324a3f0b49875fdf2c9f02ed8cb2c5ddc8acb04cf2c7323e"

  url "https://github.com/yurastegny/barttery/releases/download/v#{version}/Barttery-#{version}.dmg"
  name "Barttery"
  desc "Battery levels for your devices in the menu bar"
  homepage "https://github.com/yurastegny/barttery"

  depends_on arch: :arm64
  depends_on macos: :ventura

  app "Barttery.app"
end
