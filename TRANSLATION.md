# Translate OSMates

For whoever translates the String Catalogs, a person or Xcode's translation agent. How strings are written and synced is
in [Strings and translations](docs/development/conventions.md#strings-and-translations).

OSMates runs virtual machines on a Mac, for developers and for AI agents that work in those machines. Read a key's
comment first: it says what the text names and where it shows.

## In every language

- Keep every format specifier: `%@`, `%lld`, `${machine}`. To move one, number them all: `%2$@ of %1$@`.
- Keep product names, key names such as Return and Option, protocols, commands, file names and paths as they are.
- Use Apple's own words from System Settings and Finder.
- No em dash and no middle dot.
- Leave a text in English rather than guess, and ask in an issue.

## Vietnamese

### Tone

- Address the person as “bạn”, or leave the subject out. OSMates is “OSMates”, never “chúng tôi”.
- Sentence case everywhere, also where the English has Title Case: “Tạo snapshot”.
- A button is a bare verb: “Xóa”, “Lưu”. No “Hãy”, no “Vui lòng”.
- A question keeps its short shape: “Xóa khóa bảo mật?”. No “Bạn có chắc chắn”.
- “You can’t undo this.” is “Bạn không thể hoàn tác tác vụ này.”
- A failure starts with “Không thể”. A state is “Đang …”, “Đã …” or “Chưa …”; “Bị …” only for something bad.
- Click is “bấm”, a key is “nhấn”, tap is “chạm”.

### Writing

- Curly quotation marks “ ”, and ‘ ’ inside them. No space before `: ; ? ! .`, and … right after the word.
- “xóa”, “hủy”, “khóa”, not “xoá”, “huỷ”, “khoá”. “quản lý”, “xử lý”. Unicode NFC.
- A name in a sentence follows what it is, in quotes: “máy ảo “%@””.
- No plural: “3 máy ảo”. Fill in only the `other` form, with its number, and write `^[%lld rule](inflect: true)` as “%lld quy tắc”.
- No “lúc” before a date with a time, which macOS writes itself.

### Terms

| English | Vietnamese |
|---|---|
| machine | máy ảo |
| virtual machine | máy ảo |
| this Mac | máy Mac này |
| start | Khởi động |
| shut down | Tắt máy |
| restart | Khởi động lại |
| force stop | Bắt buộc dừng |
| pause, paused | Tạm dừng, Đã tạm dừng |
| suspend | Ngủ đông |
| resume | Tiếp tục |
| off (state) | Đã tắt |
| temporary machine | máy ảo tạm thời |
| start at login | Khởi động khi đăng nhập |
| background | trong nền |
| snapshot | snapshot |
| take a snapshot | Tạo snapshot |
| revert to a snapshot | Khôi phục về snapshot |
| restore | Khôi phục |
| undo | Hoàn tác |
| checkpoint | mốc lưu |
| clone, duplicate | Nhân bản |
| copy (a duplicate) | bản sao |
| tag | Thẻ |
| template | Mẫu |
| delete | Xóa |
| erase | Xóa |
| compact a disk | Thu gọn |
| grow a disk | Tăng kích cỡ |
| isolate | Cô lập |
| guest | avoid it; write “trong máy ảo” |
| host (a server) | máy chủ |
| host (the Mac) | máy Mac |
| processor, CPU | CPU |
| memory | Bộ nhớ |
| storage | Dung lượng |
| disk | ổ đĩa |
| disk image | ảnh đĩa |
| restore image | ảnh đĩa khôi phục |
| volume (disk) | ổ đĩa |
| display | màn hình |
| trackpad | Bàn di chuột |
| clipboard | Bảng nhớ tạm |
| passthrough | thông qua |
| attach, detach | Gắn, Tháo |
| driver | trình điều khiển |
| Secure Boot | Khởi động bảo mật |
| TPM, UEFI, ISO, IPSW, NAT | as it is |
| shared network | mạng dùng chung |
| shared folder | Thư mục được chia sẻ |
| port | Cổng |
| port forwarding | Chuyển tiếp cổng |
| allowed destinations | Đích được phép |
| open (network) | Không giới hạn |
| tailnet, Tailscale, Funnel | as it is |
| agent (AI) | agent |
| guest agent | phần mềm hỗ trợ trong máy ảo |
| agent sandbox | Sandbox cho agent |
| session | phiên |
| credential | thông tin đăng nhập |
| placeholder (of a credential) | giá trị thay thế |
| token | mã thông báo |
| passkey | Mã khóa |
| security key | Khóa bảo mật |
| recovery key | Khóa khôi phục |
| fingerprint (of a key) | dấu vân tay |
| permission | quyền |
| access to … | quyền truy cập vào … |
| allow, don't allow | Cho phép, Không cho phép |
| grant | Cấp |
| revoke | Thu hồi |
| pair | Ghép đôi |
| audit trail | nhật ký kiểm tra |
| recording (screen) | bản ghi |
| console | bảng điều khiển |
| Float on Top | Nổi trên đầu |
| Force Quit | Bắt buộc thoát |
| background service, daemon | dịch vụ nền |
| client (network) | ứng dụng khách |
| Settings | Cài đặt |
| System Settings | Cài đặt hệ thống |
| General | Cài đặt chung |
| Cancel, Done, OK | Hủy, Xong, OK |
| Not Now, Try Again | Để sau, Thử lại |
| Show in Finder | Hiển thị trong Finder |
| license, activate | Giấy phép, Kích hoạt |
| seat | chỗ |
| roam, roaming | Dùng trên nhiều máy Mac |
| store (of roaming) | kho lưu trữ |
| park, parked | Cất vào kho, Đang ở trong kho |
| engine | trình ảo hóa |
