# tpix-auto-validator-vote — โหวตเข้าอัตโนมัติ / automatic IBFT auth votes

โหนดที่ผ่านการอนุมัติบนเชน **ครบทุกข้อ** จะถูกเสนอ `ibft propose --vote auth` จาก validator ในเครื่องเชนนี้เอง
ไม่ต้องให้เจ้าของเชน SSH มาโหวตทีละตัว (ขั้น 7 ของ [runbook](../../../docs/VALIDATOR-ONBOARDING-RUNBOOK.md))

A node that passes every on-chain approval gets an `ibft propose --vote auth` from each validator running on
this host. It never votes `drop`.

## เกณฑ์ (ต้องตรงกับแอปเดสก์ท็อป TPIX-Masternode) / Eligibility

1. NodeRegistryV2 `0x0611E374…4098` — โหนดของกระเป๋าที่ stake: status **Active (1)** และ tier **Validator (3)**
2. ValidatorKYC `0x55E918D8…94a3` — `isApproved(stakingWallet) == true`
3. การผูกกุญแจจาก `GET https://tpix.online/api/v1/validators/key-bindings` (อ่านครบทุกหน้า `?cursor=`) —
   ข้อความ (รูปแบบ `TPIX Chain validator key binding`, chain_id 4289) มีกระเป๋านี้ + `validator_address` +
   `bls_public_key` ตัวเดียวกัน · `signature` กู้คืนได้กระเป๋าที่ stake · `validator_signature` กู้คืนได้
   `validator_address` (พิสูจน์ว่าคนผูกถือกุญแจ validator จริง) — ตรวจเองในเครื่อง ไม่เชื่อเว็บ
4. `validator_address` ยังไม่อยู่ในชุด IBFT (`ibft snapshot`)

ด่านเพิ่ม / extra guards: ตัว **ใหม่** (ยังไม่อยู่ใน `ibft candidates`) ผ่านเกณฑ์ **> 3 ตัวพร้อมกัน = ไม่เสนอเลย + ALERT**
(ALERT เรื่องเดิมไม่เกินชั่วโมงละครั้ง) · เสนอได้ 1 ครั้ง/ผู้สมัคร/ชั่วโมง (จำในหน่วยความจำก่อน แล้วค่อยเขียนไฟล์ —
เขียนไม่ได้ = ALERT แต่ยังจำกัดอัตราจากหน่วยความจำ · ไฟล์อ่านไม่ได้ตอนเริ่ม = ไม่เสนอใครเลย + ALERT จนกว่าจะแก้) ·
ข้ามถ้าอยู่ใน `ibft candidates` แล้ว · BLS ซ้ำกับตัวในชุด = ข้าม · node ID ต้องเป็นเพียร์กับ validator หรือ
`tpix-bootnode` ในเครื่องนี้ · ข้ามรอบเมื่อเชนไม่เดิน / มีงานถือ `/run/tpix-chain-maint.lock` / อ่านอะไรไม่ได้
(อ่านไม่ได้ติดกัน 15 รอบ = ALERT `skipped N checks in a row` — ตั้งด้วย `TPIX_AUTOVOTE_ALERT_AFTER_FAILURES`) ·
รายการผูกหน้าละไม่เกิน 2 MB / 15 วินาที — ใหญ่เกิน / เว็บบอก `truncated` / หน้าเกิน 50 = ข้ามรอบ + ALERT

ไฟล์ state เสีย (`/var/lib/tpix-auto-validator-vote/state.json`): ดู ALERT แล้วแก้หรือลบไฟล์ทิ้ง
(ลบ = ยอมให้ทุกคนถูกเสนอได้ทันทีอีกหนึ่งครั้ง — ดู `ibft candidates` ก่อน) แล้ว `systemctl restart`

ใช้ validator ที่ **รันอยู่ในเครื่องนี้** เท่านั้น (1–4 ตัว, ชื่อ `tpix-validator-N`) —
validator ที่ย้ายไปเครื่อง Windows มีตัวโหวตของแอปเดสก์ท็อปเอง เสียงรวมกันครบ `floor(N/2)+1`

## ติดตั้ง / Install (บนเครื่องเชน — ซ้อมก่อนเสมอ / dry-run first)

```bash
cd ~/TPIX-Coin && git pull
sudo docker build -t tpix-auto-validator-vote:local infrastructure/single-host/auto-validator-vote

# 1) ไฟล์ state ต้องเขียนได้โดย uid 1000 (ตัวโหวตไม่ได้รันเป็น root)
sudo mkdir -p /var/lib/tpix-auto-validator-vote
sudo chown 1000:1000 /var/lib/tpix-auto-validator-vote && sudo chmod 0750 /var/lib/tpix-auto-validator-vote

# 2) ติดตั้งเป็น service — ยังเป็นโหมดซ้อม (TPIX_AUTOVOTE_DRY_RUN=1)
sudo install -m 0600 infrastructure/single-host/auto-validator-vote/tpix-auto-validator-vote.env.example /etc/tpix-auto-validator-vote.env
sudo install -m 0644 infrastructure/single-host/auto-validator-vote/docker-socket-proxy.cfg /etc/tpix-auto-validator-vote-proxy.cfg
sudo install -m 0644 infrastructure/single-host/auto-validator-vote/tpix-auto-validator-vote.service /etc/systemd/system/
# ตั้ง TPIX_CHAIN_NETWORK ใน /etc/tpix-auto-validator-vote.env (คำสั่งหาชื่ออยู่ในไฟล์) — ไม่ตั้ง = service ไม่เริ่ม
sudo docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' tpix-validator-1
sudo nano /etc/tpix-auto-validator-vote.env
sudo systemctl daemon-reload && sudo systemctl enable --now tpix-auto-validator-vote
journalctl -u tpix-auto-validator-vote -f            # ทุกการตัดสิน (JSON หนึ่งบรรทัด)
journalctl -u tpix-auto-validator-vote -p alert      # เฉพาะ ALERT

# 3) เปิดโหวตจริง — หลังดู log ซ้อมแล้วอย่างน้อยหนึ่งวัน
sudo sed -i 's/^TPIX_AUTOVOTE_DRY_RUN=1/TPIX_AUTOVOTE_DRY_RUN=0/' /etc/tpix-auto-validator-vote.env
sudo systemctl restart tpix-auto-validator-vote
```

อัปเดตโค้ด: `git pull` → `docker build …` (คำสั่งเดิม) → ติดตั้ง `docker-socket-proxy.cfg` / `.service` ใหม่ถ้าเปลี่ยน
→ `sudo systemctl daemon-reload && sudo systemctl restart tpix-auto-validator-vote`

## ปิด / Disable

| ต้องการ | คำสั่ง |
|---|---|
| หยุดชั่วคราว (service ยังรัน แต่ข้ามทุกรอบ) | `sudo touch /var/lib/tpix-auto-validator-vote/PAUSE` · เปิดต่อ: `sudo rm …/PAUSE` |
| กลับเป็นโหมดซ้อม | ตั้ง `TPIX_AUTOVOTE_DRY_RUN=1` แล้ว `systemctl restart` |
| ปิดถาวร | `sudo systemctl disable --now tpix-auto-validator-vote` |

ปิดตัวนี้ไม่ยกเลิกเสียงที่เสนอไปแล้ว — ดู `sudo bash infrastructure/single-host/validator-vote.sh status`
(candidates ค้างของแต่ละตัว) ถ้าต้องการถอนเสียงให้ใช้ `ibft propose … --vote drop` ด้วยมือตาม runbook ข้อ 5

## ความปลอดภัย / Security notes

- **ตัวโหวตไม่เห็น `docker.sock`** — คุยผ่าน `tpix-autovote-dockerproxy` (HAProxy, `docker-socket-proxy.cfg`)
  บนเครือข่ายส่วนตัว `tpix-autovote` ไม่เปิดพอร์ตบนเครื่อง proxy ปล่อยแค่ `docker ps` และ `docker exec` เข้า
  `tpix-validator-[1-9]` / `tpix-bootnode` — สร้าง/รัน/หยุดคอนเทนเนอร์, image, volume, network = 403
  (เข้มกว่า tecnativa/docker-socket-proxy ที่ `CONTAINERS=1 POST=1` ยังปล่อย `POST /containers/create` = root บนเครื่อง)
- ด่านที่สองในโค้ด (`lib.dockerArgvAllowed`): ส่งได้แค่ `ps` และ `exec <ชื่อตรงตัว> polygon-edge ibft snapshot|candidates|propose …`
  (+ `peers list` อ่านอย่างเดียวสำหรับด่านเพียร์) · propose ต้องเป็น `--vote auth` และ exec เข้าได้เฉพาะ `tpix-validator-[1-9]`
- ตัวโหวต: uid 1000 · root fs อ่านอย่างเดียว · `--cap-drop ALL` · `no-new-privileges` · `/tmp` tmpfs · จำกัด RAM/CPU/pids
  proxy: ผู้ใช้ haproxy + กลุ่มของ docker.sock · fs อ่านอย่างเดียว · cap-drop ALL · image ตรึงด้วย digest
- ไม่มีกุญแจ ไม่มี secret — เสียงโหวตส่งผ่าน gRPC ในคอนเทนเนอร์ validator (127.0.0.1:10000) ซึ่งไม่ออกเน็ต
- เว็บถูกเจาะ/โกหก ทำได้แค่ "ซ่อน" การผูก หรือส่งการผูกรุ่นเก่าที่ทั้งกระเป๋าและกุญแจ validator เคยเซ็นจริง —
  สร้างการผูกปลอมไม่ได้เพราะลายเซ็นทั้งสองใบตรวจในเครื่อง และ stake/KYC/ชุด IBFT อ่านจากเชนตรง
- ถอดออกยังเป็นงานมือ (runbook ข้อ 5) — โค้ดนี้ส่งได้แค่ `--vote auth`

### ความเสี่ยงที่เหลือ / Residual risk

- **exec เข้า validator ยังเป็นสิทธิ์ใหญ่** proxy ตรวจ argv ข้างใน exec ไม่ได้ (เห็นแค่ path) — ถ้าโค้ด/dependency
  ในตัวโหวตถูกยึด ผู้บุกรุกส่ง exec อะไรก็ได้เข้า `tpix-validator-N` / `tpix-bootnode` ผ่าน proxy: อ่าน
  `consensus/validator.key` (กุญแจปิดบล็อก), โหวต `drop`, หรือสั่งคำสั่งใดก็ได้ในคอนเทนเนอร์ validator
  สิ่งที่ยังกันได้: ออกจากคอนเทนเนอร์ไปเป็น root บนเครื่อง (สร้างคอนเทนเนอร์ใหม่/mount ดิสก์ไม่ได้) และแตะคอนเทนเนอร์อื่น
- ตัวโหวตต่อเครือข่าย docker ของเชนเพื่ออ่าน RPC — เห็นพอร์ต JSON-RPC 8545 / libp2p ของ validator ในเครือข่ายนั้น
  (gRPC ผูก 127.0.0.1 ในคอนเทนเนอร์ จึงไม่เห็น)
- ลดเพิ่มได้ถ้าต้องการ: ให้ validator รัน polygon-edge เป็นผู้ใช้ที่อ่าน `validator.key` ไม่ได้นอกจากตัว server เอง
  หรือย้ายการโหวตไปเป็นคำสั่งบนเครื่องที่ sudoers อนุญาตเฉพาะ `validator-vote.sh` (ไม่มี exec ทั่วไป)

## เทสต์ / Tests

```bash
cd infrastructure/single-host/auto-validator-vote && npm ci && npm test
```

`test/lib.test.js` เกณฑ์ + ตัวจำกัดอัตรา + argv ที่ส่งเข้า docker ได้ (ลายเซ็นจริงด้วย ethers) ·
`test/watcher.test.js` หนึ่งรอบทั้งเส้นทางด้วย docker/เชน/เว็บปลอม · `test/bindings-client.test.js` หลายหน้า / เพดานขนาด / เวลาหมด / ETag
