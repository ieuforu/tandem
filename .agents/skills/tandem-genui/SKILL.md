---
name: tandem-genui
description: 在 Tandem macOS 聊天回复内生成离线交互卡片、数据看板、图表、排序表格和滑块估算器。用户需要可独立打开的网页或普通 Markdown 时沿用对应格式。
---

# 生成 Tandem 交互预览

把内容写成 JSON，交给 Tandem 内置的 React 和 Base UI 渲染。用用户提供或已获授权的数据，模拟数据要在副标题中标明。组件仅在本地交互，没有提交表单、读取账户或联网的能力。

1. 在当前项目准备 JSON 文件和已有的 `outputs/` 或 `work/` 目录。优先使用一张卡片，重要数字放前面，长表格可以放进开关。
2. 用 Node 22.18+ 运行此 Skill 目录下的 `node scripts/emit.mjs <输入.json> <项目>/outputs/<新文件名>.html`，路径按实际位置补全。脚本拒绝覆盖文件，成功时在标准输出打印一行标记。失败时根据校验错误修复后重试。
3. 在最终回复中单独一行原样放置该标记，不加引用或代码围栏。用一句话总结读数与可操作项。Tandem 会在回复完成后自动展开每张 GenUI 卡片。文件是 Tandem 专用数据，普通浏览器请另做独立 HTML。

## 组件格式

根对象使用 `title`、可选的 `subtitle` 和 `hint`，以及非空的 `blocks` 数组。例子如下。

```json
{"title":"每日用量","subtitle":"模拟数据","blocks":[
  {"type":"chart","style":"line","label":"请求次数","labels":["周一","周二"],"values":[8,12],"unit":" 次"},
  {"type":"switch","label":"查看明细","value":false,"blocks":[
    {"type":"table","columns":["日期","请求"],"rows":[["周一",8],["周二",12]]}
  ]}
]}
```

- `text` 填纯文本 `text`，最长 500。所有字段都按纯文本处理。
- `metrics` 填 1–6 个 `items`，每个含字符串 `label`、字符串 `value` 和可选 `note`。
- `chart` 使用 `bar` 或 `line`，标签与数值一一对应，最多 100 点。表格最多 10 列、100 行，数字用 JSON 数值，便于排序。
- `tabs` 或 `select` 填 `options`，每个选项含唯一的 `label` 和子 `blocks`。前者适合 2–5 个短标签，后者另需填控件 `label`，最多 12 个选项。默认选中首项。
- `switch` 的布尔初值控制子 `blocks` 显隐。`slider` 支持线性换算，结果等于当前值乘以 `rate` 再加可选 `offset`。例如 `{"type":"slider","label":"照片数量","min":0,"max":10000,"step":100,"value":2000,"result":{"label":"预计占用","rate":0.003,"unit":" GB"}}`。

整张卡片最多 128 KiB、40 个组件、5 层。选项内的控件各自保留数值。不要生成自定义脚本、HTML 属性或计算表达式。精确限制见 `scripts/spec.ts`。
