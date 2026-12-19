switch("path", "$projectDir/../src")
switch("define", "features.vancode.jit")
# Release-mode test binaries (faster code; assertions stay on).
switch("define", "release")
switch("opt", "speed")
