switch("path", "$projectDir/../src")
when not defined(features.vancode.registerVm):
  switch("define", "vancodeJitNim")
# Release-mode test binaries (faster code; assertions stay on).
switch("define", "release")
switch("opt", "speed")