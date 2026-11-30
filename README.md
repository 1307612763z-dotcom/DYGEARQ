# DYGEARQ

iOS 鎶栭煶銆屽己鍒舵渶楂樼敾璐ㄣ€嶈嚜绛?dylib锛堥潪瓒婄嫳锛屾敞鍏ュ紡锛夈€?
> 鐩爣鐗堟湰锛氭姈闊?**41.2.0锛?12021锛?*锛宨OS 27.0.1锛宨Phone 16 Pro Max銆?> 鏈哄埗涓?*鍙 getter 鎺ョ**锛屼笉淇敼鎶栭煶浠讳綍妯″瀷瀵硅薄銆?
## 1. 缁撹鍏堣

鎶栭煶 iOS 鍦?`AWEVideoModel` 涓婂悓鏃跺瓨鍦ㄤ袱浠界爜娴佹暟鎹細

| 瀛楁 | 鍐呭 | 瀹炴祴 |
|---|---|---|
| `bitrateModels` | 鏈嶅姟绔?*宸查€変腑**鐨?1 鏉℃祦 | count = 1 |
| `manualBitrateModels` | **瀹屾暣鐮佹祦姊瓙**锛堟竻鏅板害鑿滃崟鐨勬暟鎹簮锛?| count = 3~7 |
| `bitrateRawData` | 鍘熷鐮佹祦鏁版嵁锛堟帴鍙ｅ師濮嬶級 | 0~8 |
| `bitrateModels_origin` | 鍘熷妯″瀷鍒楄〃 | 澶氫负 0 |

鎾斁鍣ㄥ疄闄呭彇娴佽蛋鐨勬槸 `AWEVideoModel` 鐨?getter锛?
- `- (NSArray *)bitrateModels`
- `- (AWEURLModel *)playURL`
- `- (AWEVideoBSModel *)playBSModel`

鍥犳**涓嶉渶瑕佸啓鍥炴ā鍨?*锛屽彧瑕佸湪杩欎笁涓?getter 閲岃繑鍥炪€屾瀛愪腑鏈€楂樻。銆嶉偅涓€鏉″嵆鍙€?杩欐槸鏈」鐩敮涓€鐨勬牳蹇冨疄鐜帮紝涔熸槸 DYYY锛圡IT锛夐噰鐢ㄧ殑鍚岀被鎬濊矾锛涙湰椤圭洰鎶婂畠閫傞厤鍒?`manualBitrateModels` 鎵嶆槸姊瓙鐨?41.2.0 鐗堟湰锛屽苟鎸?*鍒嗚鲸鐜囦紭鍏?*閫夋。銆?
鏃ュ織瀹炴祴锛坴17锛夛細

```
閫夋。[bitrateModels] gear=1080_1_2 1080x1350 rate=539608锛堝€欓€?5锛?閫夋。[playURL]      gear=1080_鈥?getter 鍛戒腑 playBSModel: orig=(nil) manual=5
```

## 2. 鏁版嵁缁撴瀯锛圓WEVideoBSModel锛屽疄娴?21 涓?ivar锛?
```
_gearName      NSString    妗ｄ綅鍚嶏紝濡?1080_1_2 / adapt_lowest_1080_1 / 4_1_1
_qualityType   NSNumber    璐ㄩ噺鏋氫妇
_bitrate       NSNumber    鐮佺巼锛坆ps锛夛紝閫夋。涓昏渚濇嵁涔嬩竴
_playAddr      AWEURLModel 鎾斁鍦板潃锛涘垎杈ㄧ巼鍦?imageWidth/imageHeight
_isH265        NSNumber    1=H.264 / 2=ByteVC(H.265)
_realBitrate / _videoBitrate / _vGearId / _vGearTag / _uVmaf
_hdrType / _hdrBit / _videoFPS / _selectedSpeed / _videoExtra ...
```

`AWEURLModel` 鍏抽敭瀛楁锛歚originURLList`锛堝 CDN 鍦板潃锛夈€乣imageWidth`銆乣imageHeight`銆?`URLKey`銆乣fileHash`銆?
閫夋。绠楁硶锛圱weak.m `DKQPickBestModel`锛夛細

1. 鍒嗚鲸鐜囬潰绉?`imageWidth * imageHeight` 浼樺厛锛?2. 闈㈢Н鐩稿悓鍒欐瘮 `bitrate`锛?3. 杩斿洖璇?`AWEVideoBSModel`銆?
## 3. Hook 娓呭崟

| 绫?| 鏂规硶 | 浣滅敤 |
|---|---|---|
| `AWEVideoModel` | `bitrateModels` | 杩斿洖姊瓙鏈€楂樻。锛堝崟鍏冪礌鏁扮粍锛?|
| `AWEVideoModel` | `playURL` | 杩斿洖鏈€楂樻。鐨?`playAddr` |
| `AWEVideoModel` | `playBSModel` | 杩斿洖鏈€楂樻。 `AWEVideoBSModel` |
| `AWEPlayVideoViewController` | `setModel:` / `_bitrateRawDataWithVideoModel:` | 鍙璇婃柇 |
| `AWEDPlayerViewController_Merge` | `setModel:` / `updateWithPlayerModel:` / `play` | 鍙璇婃柇 |

鎵€鏈?hook 鍙浛鎹㈣繑鍥炲€硷紝**涓嶅仛浠讳綍 KVC 鍐欏叆**銆傚紑鍏筹細`gEnabled`锛堟€诲紑鍏筹級銆?`gRewriteModels`锛坓etter 鎺ョ锛夈€?
## 4. 韪╄繃鐨勫潙锛堥噸瑕侊紝鍕块噸鐘級

1. **涓嶈鍐?`bitrateModels` / `manualGearType` / `switchableGearsType`**
   - `manualGearType` 鏄灇涓撅紝涓嶆槸鏁扮粍涓嬫爣锛涘啓 manual 涓嬫爣鍒?bitrate 绱㈠紩绌洪棿浼氳秺鐣岋紱
   - 鍐欏叡浜?feed 妯″瀷浼氳Е鍙?KVO 椋庢毚锛岃〃鐜颁负銆屾挱 3 绉掗棯閫€銆嶏紝涓斾笉鍙€嗐€?2. **涓嶈 `@autoreleasepool` 鍖呬綇杩斿洖 autoreleased 瀵硅薄鐨?getter**
   - 姹犲湪 return 鏃跺洖鏀舵暟缁?鈫?璋冪敤鏂规嬁鍒版偓鍨傛寚閽堬紝蹇呭穿銆?3. **`DKQLog` 鏄?C `vsnprintf`锛屼笉鏀寔 `%@`**
   - 鍘嗗彶浜嬫晠锛氭牸寮忎覆鏀规垚 `%s` 浣嗗疄鍙備粛鏄?`id` 鈫?娈甸敊璇紱鐜板凡寮€鍚?     `-Wformat -Wformat-signedness`锛岀敱缂栬瘧鍣ㄦ嫤鎴€?4. **hook 瀹夎椤哄簭**锛氬厛 `method_getImplementation` 鍐欏叆鍏ㄥ眬鍘熷疄鐜帮紝鍐?   `method_setImplementation`锛屽惁鍒欏瓨鍦ㄣ€宧ook 宸茬敓鏁堛€佸師瀹炵幇杩樻槸 NULL銆嶇殑绐楀彛锛屼細涓㈣皟鐢ㄣ€?5. **缁ф壙鏂规硶涓嶈鏀圭埗绫?Method**锛氫細姹℃煋鏁翠釜绫绘棌锛屾瀬绔椂 `gOrig == hook` 鑷€掑綊銆?6. 鏃ュ織涓庡彇鍊煎眰鐨勫巻鍙茬己闄蜂笌淇娓呭崟瑙?`docs/瀹℃煡鎶ュ憡-*.md`銆?
## 5. 閰嶇疆涓庣洰鏍囧垎杈ㄧ巼

### 5.1 鐜扮姸锛堥粯璁わ級

涓嶉檺鍒跺垎杈ㄧ巼锛屽缁堣繑鍥?`manualBitrateModels` 姊瓙閲?*鍒嗚鲸鐜囨渶楂?*鐨勪竴妗?锛堥潰绉紭鍏堬紝鍏舵鐮佺巼锛夈€傚缁濆ぇ澶氭暟瑙嗛灏辨槸璇ヨ棰戝彲鐢ㄧ殑鏈€楂樻。銆?
### 5.2 缂栬瘧鏈熼攣瀹氱洰鏍囷紙宸叉敮鎸侊級

`Tweak.m` 椤堕儴锛?
```c
/* 鐩爣鍒嗚鲸鐜囦笂闄愶紙鐭竟鍍忕礌锛夈€? = 涓嶉檺鍒讹紝濮嬬粓鍙栨瀛愰噷鏈€楂樻。銆?*/
static const long long gTargetHeight = 0;
```

| 鎯宠 | 鍙栧€?| 琛屼负 |
|---|---|---|
| 鏈€楂橈紙榛樿锛?| `0` | 姊瓙閲屾渶楂樻。 |
| 閿?1080p | `1080` | 鍙湪鐭竟 鈮?080 鐨勫€欓€夐噷鎸戞渶楂橈紱娌℃湁鍙敤鍊欓€夋椂鍥為€€鍒版渶楂樻。 |
| 閿?1440p | `1440` | 鍚屼笂 |
| 閿?720p | `720` | 鐪佹祦閲忔ā寮?|

鏀瑰畬閲嶆柊鏋勫缓鍗冲彲锛屽惎鍔ㄦ棩蹇椾細鎵撳嵃 `targetH=鈥 鑷瘉銆?
### 5.3 杩愯鏃堕厤缃紙瑙勫垝锛屽皻鏈疄鐜帮級

鐞嗘兂褰㈡€佹槸 `Documents/DYGEARQ.conf`锛?
```ini
enabled=1
target_height=1080     # 0 = 鏈€楂?verbose=0
```

鐩墠**娌℃湁瀹炵幇**锛屽師鍥犳槸闈炶秺鐙辩幆澧冧笅 App 娌欑洅鍐呯殑鍙啓閫氶亾涓嶇ǔ瀹氾細

- WQFiles 鏄?*鍙**鐨勶紝鏃犳硶鍦ㄦ墜鏈轰笂鐩存帴鍐欒鏂囦欢锛?- 鎶栭煶榛樿涓嶅紑鍚?`UIFileSharingEnabled`锛屾枃浠?App 鐪嬩笉鍒板畠鐨?Documents锛?- 鑻ュ己琛屽疄鐜?璇绘枃浠?锛岀敤鎴锋嬁涓嶅埌缂栬緫鎵嬫锛岀瓑浜庢閰嶇疆銆?
鍥犳鐜伴樁娈垫帹鑽?*缂栬瘧鏈熷父閲?*锛?.2锛夈€傝嫢鍚庣画鍑虹幇鍙啓閫氶亾锛堜緥濡傞€氳繃娉ㄥ叆鐨?鍏朵粬鎻掍欢鍐欐枃浠躲€佹垨鍋氫竴涓甫 UI 鐨勭嫭绔嬫彃浠讹級锛屽啀鎸?5.3 鐨勯敭鍚嶅疄鐜板嵆鍙紝
涓嶉渶瑕佹敼 hook 閫昏緫銆?
## 6. 鏃ュ織

璺緞锛堝弻鍐欙級锛?
```
<App 娌欑洅>/Documents/DYGEARQ.log
<App 娌欑洅>/tmp/DYGEARQ.log
```

榛樿锛坄gVerboseLog = 0`锛夊彧鍐欙細鍚姩淇℃伅銆乭ook 瀹夎缁撴灉銆佸墠 3 鏉℃ā鍨嬫憳瑕併€佸墠 6 娆￠€夋。銆?瀹屾暣璇婃柇闇€瑕佹妸 `gVerboseLog` 鏀逛负 1 閲嶆柊缂栬瘧銆?
## 6. 鏋勫缓

### GitHub Actions锛堟帹鑽愶級

push 鍒?`main` 鍚庤嚜鍔ㄦ瀯寤猴紙`macos-15-intel` + Theos + iOS 16.5 SDK锛夛紝浜х墿锛?`DYGEARQ-dylib` 鈫?`DYGEARQ.dylib`锛坅rm64 + arm64e锛宭did 绛惧悕锛夈€?
### 鏈湴

```bash
export THEOS=~/theos
make clean all
# 浜х墿锛?theos/obj/debug/arm64/DYGEARQ.dylib
```

## 7. 瀹夎锛堥潪瓒婄嫳锛?
鐢ㄧ鍚嶅伐鍏凤紙LCSign 绛夛級娉ㄥ叆鎶栭煶 IPA锛?
1. 鍒犻櫎鏃ф彃浠舵潯鐩紙瑕嗙洊瀹夎涓嶇敓鏁堬級锛?2. 娣诲姞 `DYGEARQ.dylib`锛屾敞鍏ユ柟寮忛€夈€岄€氳繃涓荤▼搴忋€嶆垨銆岄€氳繃 LoadControl銆嶏紱
3. 绛惧悕骞跺畨瑁咃紱
4. 鎵撳紑鎶栭煶鍒疯棰戯紝瑙傚療 `Documents/DYGEARQ.log`銆?
## 8. 宸查獙璇佹晥鏋?
- AWEVideoBSModel 姊瓙 5 妗ｏ紙濡?720p 784kbps 鈫?鈥︼級锛屾挱鏀惧櫒鍙栧埌姊瓙涓渶楂樺垎杈ㄧ巼妗?  锛堢ず渚?1080x1350 / 539kbps锛夛紱
- 涓昏鐢昏川鎻愬崌鏄庢樉锛屾斁澶у悗缁嗚妭娓呮櫚锛?- v16 / v17 / v18 杩炵画楠岃瘉鏃犻棯閫€銆?
## 9. 宸茬煡闄愬埗

- 鏈嶅姟绔笉涓嬪彂鏇撮珮妗ｄ綅鏃舵棤瑙ｏ紙妯″瀷閲屾病鏈夌殑妗ｄ笉鑳藉嚟绌洪€狅級锛?- 瑕嗙洊鑼冨洿锛氱煭瑙嗛鎺ㄨ崘娴侊紙`AWEPlayVideoViewController` / `AWEDPlayerViewController_Merge`锛夛紱
  鐩存挱銆佷笅杞芥殏鏈鐩栵紱
- 鎶栭煶鍗囩骇鍚庣被鍚?瀛楁鍙兘鍙樺寲锛岄渶閲嶆柊纭涓変釜 getter 涓?`manualBitrateModels`銆?
## 10. 鑷磋阿涓庤鍙?
- getter 鎺ョ鎬濊矾鏉ヨ嚜 [Wtrwx/DYYY](https://github.com/Wtrwx/DYYY)锛圡IT锛夛紱
- 浠ｇ爜瀹℃煡缁撹瑙?`docs/瀹℃煡鎶ュ憡-Hook涓庢敼鍐欏眰.md`銆乣docs/瀹℃煡鎶ュ憡-鏃ュ織涓庡彇鍊煎眰.md`銆?
鏈」鐩互 MIT 鍗忚鍙戝竷锛岃 `LICENSE`銆?