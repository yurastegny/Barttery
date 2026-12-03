cask "barttery" do
  version "1.3.2"
  sha256 "98353afe637c6205a614d209d6ec678ed1eae65eefb0d39a7763d05b4db43421"

  url "https://github.com/yurastegny/barttery/releases/download/v#{version}/Barttery-#{version}.dmg"
  name "Barttery"
  desc "Battery levels for your devices in the menu bar"
  homepage "https://github.com/yurastegny/barttery"

  depends_on arch: :arm64
  depends_on macos: :ventura

  app "Barttery.app"
end
