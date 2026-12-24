--deepcopy:on
--define:nimPreviewHashRef

when defined release:
  --opt:speed
  when defined clang:
    --passC:"-O3 -flto"
    --passL:"-O3 -flto"
