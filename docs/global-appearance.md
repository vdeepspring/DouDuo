# 外观

整个应用跟随系统的浅色 / 深色，没有单独的外观设置（苹果设计规范的要求）。

- 页面用语义颜色（`Color.primary`、`Color.ddBackground` 等），不写死黑白。
- 视频画面上的文字和按钮固定按深色画（`theme.media`、`.environment(\.colorScheme, .dark)`），因为底下是画面。
- 网页由 `DDWebAppearance` 同步成当前外观。
