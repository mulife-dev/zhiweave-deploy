# OEM 品牌定制

平台通过自包含的 `magic.oem/v1` 配置包定义默认品牌名称、标语、页脚版权、图标与访问域名。

## 1. 使用自定义 OEM 包初始化

```sh
./initialize.sh --oem /path/to/customer-oem/oem.json
```

若需要同时临时覆盖基础域名，可叠加 `--domain example.com`（不会改动源 OEM 文件）：

```sh
./initialize.sh --oem /path/to/customer-oem/oem.json --domain example.com
```

## 2. `oem.json` 字段说明

```json
{
  "schema": "magic.oem/v1",
  "product": {
    "brandName": "示例品牌",
    "platformName": "示例平台",
    "platformShortName": "示例",
    "englishName": "Example Platform",
    "slogan": "连接数据与智能",
    "brandingFeatureAltText": "安全可靠、高效稳定、开放集成、智能分析",
    "footerTemplate": "Copyright © {year} example.com"
  },
  "access": {
    "baseDomain": "example.com"
  },
  "assets": {
    "brandIcon": "",
    "favicon": "",
    "desktopBrandingFeature": "assets/branding-feature-desktop.png",
    "mobileBrandingFeature": "assets/branding-feature-mobile.png"
  }
}
```

### 字段校验约束

- `schema` 必须为 `"magic.oem/v1"`。
- `product` 内全部 7 个字段均为必填非空单行字符串（`footerTemplate` 仅允许使用 `{year}` 占位符）。
- `assets` 中的非空路径必须使用 `assets/` 相对路径，禁止路径穿越与符号链接。
- `desktopBrandingFeature` 与 `mobileBrandingFeature` 必须同时为空或同时提供（单文件不超过 2 MiB；`brandIcon` 与 `favicon` 不超过 1 MiB）。

## 3. 重置与离线发行

- 执行 `./reset.sh` 时，若当前生效的 OEM 配置仍满足契约，将被保留。
- 执行 `./release.sh` 时，当前生效的 OEM 包与最终域名会被嵌入离线发行包，新环境不依赖原宿主路径。
