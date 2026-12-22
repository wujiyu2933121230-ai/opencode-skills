# 客户端私钥体检与修复

症状出现在客户端，根因常在客户端自己的私钥文件。默认动作是**体检并修客户端**，不动服务端的授权公钥清单。

## When to Use

- 客户端报连接超时、半开连接重连、`invalid format` / `error in libcrypto`，或认证始终不成功
- 需要判断「连不上」是客户端私钥损坏还是服务端没授权，或清理服务端滞留的未认证连接
- 不适用：SSH 端口不通、防火墙拦截或线路故障——先按 SKILL.md 的接入/连通性检查定位

## 症状分层与对应结论

| 层 | 现象 | 含义 |
|---|---|---|
| 客户端 | `Connection timed out` / `half-open (e.g. after sleep): reconnecting` | 认证没完成，客户端在反复重试 |
| 客户端 | `Load key "…": invalid format`、`(stdin) is not a public key file` | 私钥文件读不进去，PEM 解析失败 |
| 服务端 | 只有 `Connection closed by <ip> port N [preauth]`，**没有** `Accepted publickey` | 从未进入认证阶段，不是授权清单问题 |
| 服务端 | `drop connection #N … past MaxStartups` | 重试风暴把单机未认证名额打满 |
| 服务端 | fail2ban 封了客户端出口 IP（防火墙里该 IP 的 reject 计数暴涨） | 失败重试把自己封了，看起来像网络故障 |

## 第一步：验私钥本身能不能读

```bash
ssh-keygen -y -f <私钥路径>                     # 能读 → 输出公钥行；不能读 → 报错，到此为止
ssh-keygen -y -f <私钥路径> | ssh-keygen -lf -   # 拿 SHA256 指纹
```

只要这一步失败，**任何**关于「服务端不认识这把钥匙」的判断都不成立——客户端根本没能力发出认证请求。

## 指纹是唯一判据，文件名和注释都不是

`.pub` 的名字、注释（`user@host`）都可能与私钥真实内容不符，或是上一次替换留下的残骸。唯一可靠的对齐方式是两边各自算 SHA256 指纹：客户端用 `ssh-keygen -y -f <私钥> | ssh-keygen -lf -`，服务端对已授权公钥清单跑 `ssh-keygen -lf <清单文件>`。两边指纹相同才是同一把；不同再谈授权问题。

## 字节与行宽基线：少一个字节就废

OpenSSH 私钥是 PEM，按行边界解析，尾部不完整直接判损坏。先量尺寸再猜原因：

```bash
wc -c < 私钥                                  # 总字节
awk '{print length}' 私钥 | tr '\n' ' '        # 每行字符数
```

ed25519 实测基线（`ssh-keygen -t ed25519` 生成，7 行）：

| 内容 | 私钥字节 |
|---|---|
| 无 comment | 387 |
| comment 9 字符（如设备别名） | 399 |
| comment 21 字符（如 `用户@主机名`） | 411 |

行宽固定为 `35 / 70 / 70 / 70 / 70 / <剩余44或更少> / 33`。

同一把 399 字节的密钥，实测各变体的结果：

| 变体 | 字节 | `ssh-keygen -y` |
|---|---|---|
| 原佯（以 `\n` 结尾） | 399 | OK |
| 删掉末尾换行 | 398 | `error in libcrypto`（Linux OpenSSH 9.2） |
| 转成 CRLF | 406 | `error in libcrypto` |
| 正文少 1 个 base64 字符 | 398 | `error in libcrypto` |

**差 1 字节 = 末尾换行被吃掉**，最常见的一种。Windows 客户端对同一个坏文件报的是 `invalid format` 而非 `error in libcrypto`：措辞随平台变，结论一致。

## Windows 侧写入陷阱

`Set-Content` / `Out-File` / `>` / 记事本保存都会改动换行：要么补 CRLF，要么吃掉末尾换行。修法用 .NET 原语并回读长度：

```powershell
$p = "C:\Users\<用户>\.ssh\id_ed25519"
$c = [IO.File]::ReadAllText($p)
if (-not $c.EndsWith("`n")) { [IO.File]::WriteAllText($p, $c + "`n") }
(Get-Item $p).Length                  # 必须等于基线字节数
ssh-keygen -y -f $p | ssh-keygen -lf -  # 指纹必须与服务端一致
```

长度仍不对说明中间行被改过，换文件比修文件快——从源机复制原件重发。

## 服务端取证：确认对方只交换了 banner

```bash
ss -tni | grep -A1 '<客户端IP>' | grep -E 'bytes_sent|bytes_received'
```

`bytes_sent:1701` / `bytes_received:1513` / `segs_out:3 segs_in:3` 是 SSH 版本串 + KEXINIT 的量级：TCP 通了、banner 换了、密钥交换再无下文。出现这组数字就是客户端密钥问题，不是线路问题（线路问题的特征是 `syn-recv` 堆积、`retrans` 增长、握手到不了这一层）。

统计滞留与已登录会话：

```bash
ss -tnp | grep ':<SSH端口>' | grep -c '<客户端IP>'
pgrep -fc 'sshd: \[accepted\]'    # 全部处于未认证态的子进程
pgrep -fc 'sshd: root@'           # 真正已登录的会话，清理时不得触碰
```

## 清理滞留连接（只清未认证）

重试风暴攒下的 `[accepted]/[net]/[priv]` 会吃满 `MaxStartups`（默认 `10:30:100` 意味着未认证满 10 个就开始丢），让正常连接也被 `drop connection #N … past MaxStartups`。只杀存活超过 60 秒且未认证的：

```bash
for pid in $(pgrep -f 'sshd: \[(accepted|net|priv)\]'); do
  st=$(ps -o etimes= -p "$pid" | tr -d ' ')
  [ -n "$st" ] && [ "$st" -gt 60 ] && kill -9 "$pid"
 done
pgrep -fc 'sshd: root@'   # 复核：已认证会话数不应变化
```

治本方向是限制单来源未认证并发（`PerSourceMaxStartups`），而不是单纯抬 `MaxStartups`——单机跳板被一个客户端刷满时，抬上限只是让更多坏连接堆着。

## 交付私钥

从源机直接复制原件（不经终端回显，密钥类文本会被脱敏改字符），`chmod 600`，写成独立文件后用 MEDIA 文件卡片发给本人：

```python
shutil.copyfile(src_key, "/root/key-delivery/id_ed25519_<别名>")
os.chmod("/root/key-delivery/id_ed25519_<别名>", 0o600)
```

落地后先在本机 `ssh-keygen -y` 验一遍再发。本人确认能连后**立即删除**导出副本与 scratch 里的中间文件，不留第二份私钥。

## 修复后的验收

1. 客户端 `ssh-keygen -y -f <私钥> | ssh-keygen -lf -` 的指纹与服务端公钥清单里的条目一致
2. 服务端日志出现 `Accepted publickey for <user> from <客户端IP> … SHA256:<同一指纹>`
3. 服务端 `pgrep -fc 'sshd: \[accepted\]'` 归零或回落
4. 若该 IP 曾被 fail2ban 封，确认已解封：封禁列表不再包含它，且防火墙规则无残留元素
