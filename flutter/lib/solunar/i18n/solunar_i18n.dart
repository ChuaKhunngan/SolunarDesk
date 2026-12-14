import 'dart:ui' show PlatformDispatcher;

/// SolunarDesk 6-language i18n dictionary:
/// 简体中文 (zh-CN), 繁體中文 (zh-TW), English (en), 日本語 (ja), 한국어 (ko), Español (es).
///
/// Design: canonical `zh-CN` strings are used as keys so `zh-CN` returns zero-overhead
/// identity and any unmapped string degrades gracefully instead of showing raw keys.
class SolunarI18n {
  SolunarI18n._();

  static const List<String> supportedLanguages = [
    '简体中文',
    '繁體中文',
    'English',
    '日本語',
    '한국어',
    'Español',
  ];

  static String _langCode = detectSystemLanguage();
  static String get langCode => _langCode;

  static String get displayName => _codeToDisplay[_langCode] ?? 'English';

  /// Detects the OS locale and maps it to one of the 6 supported languages.
  /// Any unsupported locale falls back to English ('en').
  static String detectSystemLanguage() {
    try {
      final locale = PlatformDispatcher.instance.locale;
      final lang = locale.languageCode.toLowerCase();
      final script = (locale.scriptCode ?? '').toLowerCase();
      final country = (locale.countryCode ?? '').toUpperCase();
      if (lang == 'zh') {
        if (script == 'hant' ||
            country == 'TW' ||
            country == 'HK' ||
            country == 'MO') {
          return 'zh-TW';
        }
        return 'zh-CN';
      }
      if (lang == 'ja') return 'ja';
      if (lang == 'ko') return 'ko';
      if (lang == 'es') return 'es';
      return 'en';
    } catch (_) {
      return 'en';
    }
  }

  /// Initializes the active language for any window/isolate (main, remote,
  /// installer, etc.) from persisted options, falling back to system locale
  /// (or English if unsupported).
  static void initFromSaved(String? savedSolunarLang, String? savedRustLang) {
    if (savedSolunarLang != null && savedSolunarLang.trim().isNotEmpty) {
      setLanguage(displayFromCode(savedSolunarLang.trim()));
      return;
    }
    if (savedRustLang != null && savedRustLang.trim().isNotEmpty) {
      setLanguage(displayFromCode(savedRustLang.trim()));
      return;
    }
    setLanguage(detectSystemLanguage());
  }

  static const Map<String, String> _displayToCode = {
    '简体中文': 'zh-CN',
    '繁體中文': 'zh-TW',
    'English': 'en',
    '日本語': 'ja',
    '한국어': 'ko',
    'Español': 'es',
  };

  static const Map<String, String> _codeToDisplay = {
    'zh-CN': '简体中文',
    'zh-TW': '繁體中文',
    'en': 'English',
    'ja': '日本語',
    'ko': '한국어',
    'es': 'Español',
  };

  /// RustDesk native `lang` option code for remote session windows/dialogs.
  static String rustLangCode(String displayOrCode) {
    final code = _displayToCode[displayOrCode] ?? displayOrCode;
    return switch (code) {
      'zh-CN' => 'cn',
      'zh-TW' => 'tw',
      'en' => 'en',
      'ja' => 'ja',
      'ko' => 'ko',
      'es' => 'es',
      _ => 'en',
    };
  }

  static String displayFromCode(String? raw) {
    if (raw == null || raw.isEmpty) {
      return _codeToDisplay[detectSystemLanguage()] ?? 'English';
    }
    final lower = raw.toLowerCase();
    if (lower == 'cn' || lower == 'zh-cn' || lower == 'zh_cn') return '简体中文';
    if (lower == 'tw' || lower == 'zh-tw' || lower == 'zh_tw') return '繁體中文';
    if (lower == 'en' || lower.startsWith('en-') || lower.startsWith('en_')) {
      return 'English';
    }
    if (lower == 'ja' || lower == 'jp' || lower.startsWith('ja')) return '日本語';
    if (lower == 'ko' || lower == 'kr' || lower.startsWith('ko')) return '한국어';
    if (lower == 'es' || lower.startsWith('es')) return 'Español';
    return _codeToDisplay[raw] ??
        (supportedLanguages.contains(raw) ? raw : 'English');
  }

  static void setLanguage(String displayOrCode) {
    _langCode = _displayToCode[displayOrCode] ??
        (_codeToDisplay.containsKey(displayOrCode) ? displayOrCode : 'en');
  }

  static String tr(String zh, [Map<String, String>? args]) {
    String out = zh;
    if (_langCode != 'zh-CN') {
      final entry = _dict[zh];
      if (entry != null) {
        final idx = switch (_langCode) {
          'zh-TW' => 0,
          'en' => 1,
          'ja' => 2,
          'ko' => 3,
          'es' => 4,
          _ => -1,
        };
        if (idx >= 0 && idx < entry.length && entry[idx].isNotEmpty) {
          out = entry[idx];
        }
      }
    }
    if (args != null && args.isNotEmpty) {
      args.forEach((k, v) {
        out = out.replaceAll('{$k}', v);
      });
    }
    return out;
  }

  // Value order per key: [zh-TW, en, ja, ko, es]
  static const Map<String, List<String>> _dict = {
    // Common & badges
    '内置内核': ['內建核心', 'Built-in Kernel', '内蔵カーネル', '내장 커널', 'Núcleo integrado'],
    '外部插件': ['外部外掛', 'External Plugin', '外部プラグイン', '외부 플러그인', 'Complemento externo'],
    '多端口探测、UPnP/NAT-PMP 映射、KCP 独立键鼠通道': [
      '多連接埠探測、UPnP/NAT-PMP 映射、KCP 獨立鍵鼠通道',
      'Multi-port probe, UPnP/NAT-PMP mapping, KCP & dedicated input lane',
      'マルチポート探索、UPnP/NAT-PMP、KCP 独立入力レーン',
      '멀티포트 탐색, UPnP/NAT-PMP, KCP 독립 입력 레인',
      'Sondeo multipuerto, UPnP/NAT-PMP, KCP y canal de entrada dedicado',
    ],
    '原版 RustDesk 内核兼容模式（标准 21116 与原生打洞）': [
      '原版 RustDesk 核心相容模式（標準 21116 與原生打洞）',
      'Vanilla RustDesk compatibility mode (standard 21116 & native punch)',
      '標準 RustDesk 互換モード（標準 21116 とネイティブ接続）',
      '기본 RustDesk 호환 모드 (표준 21116 및 기본 홀펀칭)',
      'Modo compatible con RustDesk estándar (puerto 21116 y NAT nativo)',
    ],
    '挂载外部 libsolunar_net 动态库实现自定义传输策略': [
      '掛載外部 libsolunar_net 動態庫實現自訂傳輸策略',
      'Load external libsolunar_net dynamic library for custom transport & CC',
      '外部 libsolunar_net 動的ライブラリを読み込みカスタム転送制御を使用',
      '외부 libsolunar_net 동적 라이브러리로 사용자 지정 전송/혼잡 제어 적용',
      'Carga una biblioteca externa libsolunar_net para transporte personalizado',
    ],
    // Installer page
    '安装 SolunarDesk': ['安裝 SolunarDesk', 'Install SolunarDesk', 'SolunarDesk をインストール', 'SolunarDesk 설치', 'Instalar SolunarDesk'],
    '将 SolunarDesk 安装到本机系统目录，并注册后台服务以支持无人值守远程访问。': [
      '將 SolunarDesk 安裝到本機系統目錄，並註冊背景服務以支援無人值守遠端存取。',
      'Install SolunarDesk to your system and register the background service for unattended remote access.',
      'SolunarDesk をシステムにインストールし、無人リモートアクセス用のバックグラウンドサービスを登録します。',
      'SolunarDesk를 시스템에 설치하고 무인 원격 액세스용 백그라운드 서비스를 등록합니다.',
      'Instala SolunarDesk en tu sistema y registra el servicio en segundo plano para acceso desatendido.',
    ],
    '安装路径': ['安裝路徑', 'Installation Path', 'インストール先', '설치 경로', 'Ruta de instalación'],
    '更改路径': ['變更路徑', 'Change Path', 'パスを変更', '경로 변경', 'Cambiar ruta'],
    '创建开始菜单快捷方式': ['建立開始功能表捷徑', 'Create Start Menu shortcuts', 'スタートメニューにショートカットを作成', '시작 메뉴 바로가기 만들기', 'Crear accesos en el menú Inicio'],
    '创建桌面图标': ['建立桌面圖示', 'Create Desktop icon', 'デスクトップアイコンを作成', '바탕 화면 아이콘 만들기', 'Crear icono en el escritorio'],
    '安装虚拟打印机驱动': ['安裝虛擬印表機驅動', 'Install SolunarDesk Virtual Printer', '仮想プリンタードライバーをインストール', '가상 프린터 드라이버 설치', 'Instalar impresora virtual'],
    'SolunarDesk 基于 AGPL-3.0 协议开源，点击安装即表示您同意按开源许可条款使用本软件。': [
      'SolunarDesk 基於 AGPL-3.0 授權開源，點擊安裝即表示您同意依開源授權條款使用本軟體。',
      'SolunarDesk is open-source software licensed under AGPL-3.0. By installing, you agree to the license terms.',
      'SolunarDesk は AGPL-3.0 ライセンスのオープンソースソフトウェアです。インストールすることでライセンス条項に同意したものとみなされます。',
      'SolunarDesk는 AGPL-3.0 라이선스 오픈소스 소프트웨어입니다. 설치 시 라이선스 약관에 동의하게 됩니다.',
      'SolunarDesk es software de código abierto bajo licencia AGPL-3.0. Al instalar, aceptas los términos de la licencia.',
    ],
    '查看项目主页与开源协议 (GitHub)': ['檢視專案主頁與開源授權 (GitHub)', 'View Repository & License (GitHub)', 'リポジトリとライセンスを見る (GitHub)', '저장소 및 라이선스 보기 (GitHub)', 'Ver repositorio y licencia (GitHub)'],
    '同意并安装': ['同意並安裝', 'Accept & Install', '同意してインストール', '동의 및 설치', 'Aceptar e instalar'],
    '无需安装直接运行': ['無需安裝直接執行', 'Run without installing', 'インストールせずに実行', '설치 없이 실행', 'Ejecutar sin instalar'],
    '正在安装 SolunarDesk...': ['正在安裝 SolunarDesk...', 'Installing SolunarDesk...', 'SolunarDesk をインストール中...', 'SolunarDesk 설치 중...', 'Instalando SolunarDesk...'],
    '未生效': ['未生效', 'WIP', '未実装', '미구현', 'WIP'],
    '取消': ['取消', 'Cancel', 'キャンセル', '취소', 'Cancelar'],
    '应用': ['套用', 'Apply', '適用', '적용', 'Aplicar'],
    '关闭': ['關閉', 'Close', '閉じる', '닫기', 'Cerrar'],
    '最小化': ['最小化', 'Minimize', '最小化', '최소화', 'Minimizar'],
    '最大化 / 还原': ['最大化 / 還原', 'Maximize / Restore', '最大化 / 元に戻す', '최대화 / 복원', 'Maximizar / Restaurar'],
    '在线': ['線上', 'Online', 'オンライン', '온라인', 'En línea'],
    '离线': ['離線', 'Offline', 'オフライン', '오프라인', 'Desconectado'],
    '已连接': ['已連線', 'Connected', '接続済み', '연결됨', 'Conectado'],
    '读取中...': ['讀取中...', 'Loading...', '読み込み中...', '불러오는 중...', 'Cargando...'],

    // Titlebar & navigation
    '控制台': ['控制台', 'Console', 'コンソール', '콘솔', 'Consola'],
    '偏好设置': ['偏好設定', 'Settings', '設定', '설정', 'Ajustes'],
    '文件传输': ['檔案傳輸', 'File Transfer', 'ファイル転送', '파일 전송', 'Transferencia'],
    '远程终端': ['遠端終端機', 'Terminal', 'ターミナル', '터미널', 'Terminal'],
    '服务器与传输状态': ['伺服器與傳輸狀態', 'Server & Transport Status', 'サーバーと転送状態', '서버 및 전송 상태', 'Estado del servidor y transporte'],
    '查看服务器与传输状态': ['檢視伺服器與傳輸狀態', 'View server & transport status', 'サーバー状態を表示', '서버 및 전송 상태 보기', 'Ver estado del servidor'],
    '● 已就绪': ['● 已就緒', '● Ready', '● 準備完了', '● 준비됨', '● Listo'],
    '● 就绪': ['● 就緒', '● Ready', '● 準備完了', '● 준비됨', '● Listo'],
    '● 连接中': ['● 連線中', '● Connecting', '● 接続中', '● 연결 중', '● Conectando'],
    '● 未连接': ['● 未連線', '● Offline', '● 未接続', '● 연결 안 됨', '● Desconectado'],
    '信令已就绪': ['信令已就緒', 'Signal Ready', 'シグナル準備完了', '시그널 준비됨', 'Señal lista'],
    '正在连接信令...': ['正在連線信令...', 'Connecting...', '接続中...', '연결 중...', 'Conectando...'],
    '未连接服务器': ['未連線伺服器', 'Disconnected', '未接続', '서버 미연결', 'Sin conexión'],
    '信令服务器': ['信令伺服器', 'Signal Server', 'シグナルサーバー', '시그널 서버', 'Servidor de señal'],
    '中继服务器': ['中繼伺服器', 'Relay Server', 'リレーサーバー', '릴레이 서버', 'Servidor relay'],
    '当前网络内核': ['目前網路核心', 'Active Net Kernel', 'ネットワークカーネル', '네트워크 커널', 'Núcleo de red'],
    '默认节点': ['預設節點', 'Default Node', 'デフォルトノード', '기본 노드', 'Nodo predeterminado'],
    '自动协商': ['自動協商', 'Auto', '自動ネゴシエーション', '자동 협상', 'Automático'],
    '已开启': ['已開啟', 'Enabled', 'オン', '켜짐', 'Activado'],
    '手动配置': ['手動設定', 'Manual', '手動設定', '수동 설정', 'Manual'],
    '配置网络与模块 →': ['設定網路與模組 →', 'Configure Network & Modules →', 'ネットワークとモジュールを設定 →', '네트워크 및 모듈 설정 →', 'Configurar red y módulos →'],
    '当前：Lunar 深色（点击切换至 Solar 浅色）': ['目前：Lunar 深色（點擊切換至 Solar 淺色）', 'Theme: Lunar Dark (click for Solar Light)', '現在：Lunar ダーク（クリックでライトへ）', '현재: Lunar 다크 (클릭하여 라이트로 전환)', 'Tema: Lunar Oscuro (clic para Claro)'],
    '当前：Solar 浅色（点击切换至跟随系统）': ['目前：Solar 淺色（點擊切換至跟隨系統）', 'Theme: Solar Light (click for Follow System)', '現在：Solar ライト（クリックでシステム追従へ）', '현재: Solar 라이트 (클릭하여 시스템 설정 따르기)', 'Tema: Solar Claro (clic para Seguir sistema)'],
    '当前：跟随系统（点击切换至 Lunar 深色）': ['目前：跟隨系統（點擊切換至 Lunar 深色）', 'Theme: Follow System (click for Lunar Dark)', '現在：システムに合わせる（クリックでダークへ）', '현재: 시스템 설정 따르기 (클릭하여 다크로 전환)', 'Tema: Seguir sistema (clic para Oscuro)'],

    // Sidebar — Local Host Card & Switches
    '本机桌面': ['本機桌面', 'This Desktop', 'このデスクトップ', '이 데스크톱', 'Este escritorio'],
    '● 允许被控': ['● 允許被控', '● Accepting', '● 接続許可中', '● 제어 허용됨', '● Aceptando'],
    '● 已暂停被控': ['● 已暫停被控', '● Paused', '● 一時停止中', '● 일시 중지됨', '● Pausado'],
    '复制本机 ID': ['複製本機 ID', 'Copy Device ID', 'デバイス ID をコピー', '기기 ID 복사', 'Copiar ID'],
    '显示/隐藏一次性密码': ['顯示/隱藏一次性密碼', 'Show / Hide One-Time Password', 'ワンタイムパスワードを表示/非表示', '일회용 비밀번호 표시/숨기기', 'Mostrar/ocultar contraseña temporal'],
    '刷新一次性密码': ['重新整理一次性密碼', 'Refresh One-Time Password', 'ワンタイムパスワードを更新', '일회용 비밀번호 새로고침', 'Actualizar contraseña temporal'],
    '复制一次性密码': ['複製一次性密碼', 'Copy One-Time Password', 'ワンタイムパスワードをコピー', '일회용 비밀번호 복사', 'Copiar contraseña temporal'],
    '仅通过点击确认接入': ['僅透過點擊確認接入', 'Accept via click only', 'クリック承認のみ', '클릭 승인만 허용', 'Aceptar solo con clic'],
    '已启用固定密码': ['已啟用固定密碼', 'Permanent password active', '固定パスワード有効', '고정 비밀번호 활성화됨', 'Contraseña fija activa'],
    '尚未设置固定密码': ['尚未設定固定密碼', 'Permanent password not set', '固定パスワード未設定', '고정 비밀번호 미설정', 'Sin contraseña fija'],
    '仅点击确认': ['僅點擊確認', 'Click only', 'クリックのみ', '클릭만 허용', 'Solo clic'],
    '仅一次性密码': ['僅一次性密碼', 'One-time only', '一時パスワードのみ', '일회용만 사용', 'Solo temporal'],
    '仅固定密码': ['僅固定密碼', 'Permanent only', '固定パスワードのみ', '고정 비밀번호만', 'Solo fija'],
    '一次性 + 固定密码': ['一次性 + 固定密碼', 'OTP + Fixed', '一時 + 固定', '일회용 + 고정', 'Temp. + Fija'],
    '设置固定密码': ['設定固定密碼', 'Set Password', '固定パス設定', '고정 비번 설정', 'Fijar clave'],
    '修改固定密码': ['修改固定密碼', 'Change Password', 'パスワードを変更', '비밀번호 변경', 'Cambiar fija'],
    '密码设置': ['密碼設定', 'Password Settings', 'パスワード設定', '비밀번호 설정', 'Ajustes de clave'],
    '允许被控': ['允許被控', 'Allow Control', 'リモート制御を許可', '원격 제어 허용', 'Permitir control'],
    '已开启 · 他人可通过本机 ID 发起连接': ['已開啟 · 他人可透過本機 ID 發起連線', 'On · Peers can connect using this ID', 'オン · この ID で接続を受け付けます', '켜짐 · 이 ID로 원격 연결을 허용합니다', 'Activado · Pueden conectarse con este ID'],
    '已暂停 · 拒绝所有新的远程接入请求': ['已暫停 · 拒絕所有新的遠端接入請求', 'Paused · Rejecting all new incoming requests', '一時停止 · 新規の受信接続を拒否します', '일시 중지됨 · 새 원격 연결 요청 거부', 'Pausado · Rechazando nuevas conexiones'],
    '自动模式': ['自動模式', 'Auto Mode', '自動モード', '자동 모드', 'Modo automático'],
    '选择显示器': ['選擇顯示器', 'Select Monitor', 'モニター選択', '모니터 선택', 'Seleccionar monitor'],
    '已开启智能自动模式：已启用 Solunar Pulse、硬件加速、高刷串流与跨平台键位自适应': [
      '已開啟智慧自動模式：已啟用 Solunar Pulse、硬體加速、高更新率串流與跨平台鍵位自適應',
      'Smart Auto Mode enabled: Solunar Pulse, hardware codec, 120Hz streaming & cross-OS keymap active',
      'スマート自動モードを有効化：Solunar Pulse・ハードウェア加速・高リフレッシュ・OS間キー配列自動調整を適用しました',
      '스마트 자동 모드 활성화: Solunar Pulse, 하드웨어 가속, 고주사율 스트리밍 및 OS 간 키맵 자동 적용',
      'Modo automático inteligente activado: Solunar Pulse, aceleración por hardware, 120Hz y mapa de teclas multiplataforma',
    ],
    '已关闭自动模式：可自由调整网络与串流参数': [
      '已關閉自動模式：可自由調整網路與串流參數',
      'Auto Mode disabled: you can customize network and streaming settings freely',
      '自動モードをオフにしました：ネットワークと配信設定を自由に調整できます',
      '자동 모드 꺼짐: 네트워크 및 스트리밍 설정을 자유롭게 조정할 수 있습니다',
      'Modo automático desactivado: puedes ajustar libremente la red y la transmisión',
    ],
    '已开启 · 自动使用推荐网络模块与传输参数': ['已開啟 · 自動使用推薦網路模組與傳輸參數', 'On · Using recommended net kernel & transport', 'オン · 推奨ネットワークモジュールを使用中', '켜짐 · 권장 네트워크 모듈과 전송 설정 사용', 'Activado · Usando núcleo de red recomendado'],
    '手动模式 · 使用「设置 → 网络」中的自定义配置': ['手動模式 · 使用「設定 → 網路」中的自訂設定', 'Manual · Using custom config in Settings → Network', '手動 ·「設定 → ネットワーク」の構成を使用', '수동 ·「설정 → 네트워크」의 사용자 설정 사용', 'Manual · Usando ajustes de Red personalizados'],

    // System Notice Cards (macOS permissions & Windows portable install)
    '便携模式运行中': ['可攜模式執行中', 'Running in Portable Mode', 'ポータブルモードで実行中', '포터블 모드로 실행 중', 'Modo portátil activo'],
    '安装到 SolunarDesk 后支持开机自启、UAC 与锁屏被控': ['安裝至 SolunarDesk 後支援開機自啟、UAC 與鎖屏被控', 'Install SolunarDesk for auto-start, UAC & lock-screen control', 'インストールすると自動起動・UAC・ロック画面制御に対応します', '설치하면 자동 시작, UAC 및 잠금 화면 제어가 가능합니다', 'Instala SolunarDesk para inicio automático, UAC y pantalla de bloqueo'],
    '一键安装': ['一鍵安裝', 'Install Now', 'インストール', '지금 설치', 'Instalar'],
    '后台服务未安装': ['背景服務未安裝', 'Background Service Not Installed', 'バックグラウンドサービス未インストール', '백그라운드 서비스 미설치', 'Servicio no instalado'],
    '安装 SolunarDesk 服务以启用系统级被控': ['安裝 SolunarDesk 服務以啟用系統級被控', 'Install SolunarDesk service for system-level control', 'システムレベルの制御のためサービスをインストールします', '시스템 수준 제어를 위해 서비스를 설치하세요', 'Instala el servicio para control a nivel de sistema'],
    '安装服务': ['安裝服務', 'Install Service', 'サービスをインストール', '서비스 설치', 'Instalar servicio'],
    '检测到更高便携版本': ['偵測到更高可攜版本', 'Newer Portable Version Detected', '新しいポータブル版を検出', '더 높은 포터블 버전 감지됨', 'Nueva versión portátil detectada'],
    '已安装版本低于当前程序，可一键覆盖升级': ['已安裝版本低於目前程式，可一鍵覆蓋升級', 'Installed version is older; upgrade in one click', 'インストール版が古いためワンクリックで更新できます', '설치된 버전이 이전 버전입니다. 원클릭 업그레이드 가능', 'La versión instalada es anterior; actualiza en un clic'],
    '升级安装': ['升級安裝', 'Upgrade', 'アップグレード', '업그레이드', 'Actualizar'],
    '需要屏幕录制权限': ['需要螢幕錄製權限', 'Screen Recording Required', '画面収録の権限が必要です', '화면 기록 권한 필요', 'Se requiere grabación de pantalla'],
    '授予「屏幕录制」权限后才能被远端查看桌面': ['授予「螢幕錄製」權限後才能被遠端檢視桌面', 'Grant Screen Recording so peers can view your desktop', 'リモート表示のため「画面収録」を許可してください', '원격 화면 보기를 위해 화면 기록 권한을 허용하세요', 'Concede Grabación de pantalla para ver tu escritorio'],
    '需要辅助功能权限': ['需要輔助使用權限', 'Accessibility Required', 'アクセシビリティ権限が必要です', '손쉬운 사용 권한 필요', 'Se requiere Accesibilidad'],
    '授予「辅助功能」权限后才能响应远端键鼠控制': ['授予「輔助使用」權限後才能回應遠端鍵鼠控制', 'Grant Accessibility for remote mouse & keyboard input', 'リモート操作のため「アクセシビリティ」を許可してください', '원격 키보드/마우스 제어를 위해 손쉬운 사용을 허용하세요', 'Concede Accesibilidad para control remoto de teclado y ratón'],
    '需要输入监控权限': ['需要輸入監控權限', 'Input Monitoring Required', '入力監視の権限が必要です', '입력 모니터링 권한 필요', 'Se requiere supervisión de entrada'],
    '授予「输入监控」权限以启用快捷键与输入转发': ['授予「輸入監控」權限以啟用快速鍵與輸入轉發', 'Grant Input Monitoring for shortcuts & input forwarding', 'ショートカット転送のため「入力監視」を許可してください', '단축키 및 입력 전달을 위해 입력 모니터링을 허용하세요', 'Concede Supervisión de entrada para atajos y teclado'],
    '去授权': ['前往授權', 'Grant', '許可する', '권한 허용', 'Conceder'],
    '后台服务未就绪': ['背景服務未就緒', 'Daemon Service Not Ready', 'デーモンサービス未準備', '백그라운드 데몬 미준비', 'Servicio demonio no listo'],
    '安装 SolunarDesk 守护服务以支持开机自启': ['安裝 SolunarDesk 守護服務以支援開機自啟', 'Install SolunarDesk daemon to enable auto-start', '自動起動のためデーモンサービスをインストールします', '자동 시작을 위해 SolunarDesk 데몬을 설치하세요', 'Instala el servicio demonio para inicio automático'],
    '开机自启（无人值守）': ['開機自啟（無人值守）', 'Launch at Boot (Unattended)', 'システム起動時に自動開始（無人）', '부팅 시 자동 시작 (무인)', 'Iniciar al arrancar (desatendido)'],
    '守护服务已安装 · 开机自动启动，支持锁屏与 UAC 被控': ['守護服務已安裝 · 開機自動啟動，支援鎖定畫面與 UAC 被控', 'Daemon installed · Starts at boot with lock-screen & UAC support', 'デーモン導入済み・起動時に自動開始（ロック画面/UAC対応）', '데몬 설치됨 · 부팅 시 자동 시작 (잠금 화면 및 UAC 지원)', 'Demonio instalado · Inicia al arrancar con soporte de bloqueo y UAC'],
    '未安装系统守护服务 · 开启后支持开机自启与无人值守': ['未安裝系統守護服務 · 開啟後支援開機自啟與無人值守', 'Daemon not installed · Enable for boot auto-start & unattended access', 'デーモン未導入・有効化すると起動時自動開始と無人接続に対応', '데몬 미설치 · 활성화하면 부팅 시 자동 시작 및 무인 접속 지원', 'Demonio no instalado · Activa para inicio automático y acceso desatendido'],

    // HomeView
    '最近': ['最近', 'Recent', '最近', '최근', 'Recientes'],
    '收藏': ['收藏', 'Favorites', 'お気に入り', '즐겨찾기', 'Favoritos'],
    '切换卡片 / 列表视图': ['切換卡片 / 清單檢視', 'Toggle Grid / List View', 'グリッド / リスト切替', '카드 / 목록 보기 전환', 'Cambiar vista cuadrícula / lista'],
    '发起连接': ['發起連線', 'Connect', '接続', '연결하기', 'Conectar'],
    '暂无收藏设备': ['暫無收藏裝置', 'No Favorite Devices', 'お気に入りデバイスがありません', '즐겨찾는 기기가 없습니다', 'Sin dispositivos favoritos'],
    '暂无最近连接记录': ['暫無最近連線記錄', 'No Recent Connections', '最近の接続履歴がありません', '최근 연결 기록이 없습니다', 'Sin conexiones recientes'],
    '点击下方按钮或按 ⌘K / Ctrl+K 输入远端设备码即可建立连接；若使用自建信令服务器，可在「偏好设置 → 网络」配置。': [
      '點擊下方按鈕或按 ⌘K / Ctrl+K 輸入遠端裝置碼即可建立連線；若使用自建信令伺服器，可在「偏好設定 → 網路」設定。',
      'Click below or press ⌘K / Ctrl+K to enter a remote ID. Configure a self-hosted signal server in Settings → Network.',
      '下のボタンまたは ⌘K / Ctrl+K でリモート ID を入力して接続します。自前サーバーは「設定 → ネットワーク」で設定できます。',
      '아래 버튼을 누르거나 ⌘K / Ctrl+K로 원격 ID를 입력해 연결하세요. 자체 시그널 서버는「설정 → 네트워크」에서 설정할 수 있습니다.',
      'Haz clic abajo o pulsa ⌘K / Ctrl+K para introducir un ID remoto. Configura tu servidor en Ajustes → Red.',
    ],
    '{count} 台设备在线 · 双击卡片快速连接，点击 ⋮ 查看全部操作': [
      '{count} 台裝置線上 · 雙擊卡片快速連線，點擊 ⋮ 檢視全部操作',
      '{count} online · Double-click a card to connect, click ⋮ for more',
      '{count} 台オンライン · ダブルクリックで接続、⋮ でメニュー表示',
      '{count}대 온라인 · 카드를 더블클릭해 연결, ⋮ 눌러 전체 메뉴 보기',
      '{count} en línea · Doble clic para conectar, clic en ⋮ para más',
    ],
    '连接桌面': ['連線桌面', 'Connect', '接続', '데스크톱 연결', 'Conectar'],
    '文件': ['檔案', 'Files', 'ファイル', '파일', 'Archivos'],
    '加入收藏': ['加入收藏', 'Add to Favorites', 'お気に入りに追加', '즐겨찾기 추가', 'Añadir a favoritos'],
    '取消收藏': ['取消收藏', 'Remove Favorite', 'お気に入り解除', '즐겨찾기 해제', 'Quitar de favoritos'],
    '已收藏': ['已收藏', 'Favorited', 'お気に入り', '즐겨찾기', 'Favorito'],
    '最近连接': ['最近連線', 'Recent', '最近の接続', '최근 연결', 'Reciente'],
    '输入密码连接': ['輸入密碼連線', 'Connect with Password', 'パスワードを入力して接続', '비밀번호 입력 후 연결', 'Conectar con contraseña'],
    '清除已保存密码': ['清除已儲存密碼', 'Forget Saved Password', '保存済みパスワードを削除', '저장된 비밀번호 삭제', 'Olvidar contraseña guardada'],
    '打开远程终端': ['開啟遠端終端機', 'Open Terminal', 'ターミナルを開く', '원격 터미널 열기', 'Abrir terminal'],
    'TCP 隧道': ['TCP 隧道', 'TCP Tunnel', 'TCP トンネル', 'TCP 터널', 'Túnel TCP'],
    '查看摄像头': ['檢視攝影機', 'View Camera', 'カメラを表示', '카메라 보기', 'Ver cámara'],
    '网络唤醒 (WoL)': ['網路喚醒 (WoL)', 'Wake on LAN', 'Wake on LAN', 'Wake on LAN', 'Wake on LAN'],
    '编辑别名与标签': ['編輯別名與標籤', 'Edit Alias & Tags', 'エイリアスとタグを編集', '별칭 및 태그 편집', 'Editar alias y etiquetas'],

    // Modals
    '连接到远程设备': ['連線到遠端裝置', 'Connect to Remote Device', 'リモートデバイスに接続', '원격 기기에 연결', 'Conectar a dispositivo remoto'],
    '输入 9 位 Solunar ID 或局域网 IP 地址，或点击下方常用设备': [
      '輸入 9 位 Solunar ID 或區域網路 IP 位址，或點擊下方常用裝置',
      'Enter a 9-digit Solunar ID or LAN IP, or pick a recent peer below',
      '9桁の Solunar ID または LAN IP を入力するか、下のデバイスを選択',
      '9자리 Solunar ID 또는 LAN IP를 입력하거나 아래 기기를 선택하세요',
      'Introduce un ID de 9 dígitos o IP local, o elige un equipo abajo',
    ],
    '例如：719 304 821 或 192.168.1.24': ['例如：719 304 821 或 192.168.1.24', 'e.g. 719 304 821 or 192.168.1.24', '例：719 304 821 または 192.168.1.24', '예: 719 304 821 또는 192.168.1.24', 'Ej.: 719 304 821 o 192.168.1.24'],
    '快速填入': ['快速填入', 'Quick Fill', 'クイック入力', '빠른 입력', 'Rellenar'],
    '连接方式': ['連線方式', 'Connection Mode', '接続モード', '연결 방식', 'Modo de conexión'],
    '控制桌面': ['控制桌面', 'Remote Desktop', 'デスクトップ制御', '데스크톱 제어', 'Escritorio remoto'],
    '仅查看 / RDP': ['僅檢視 / RDP', 'View Only / RDP', '表示のみ / RDP', '보기 전용 / RDP', 'Solo ver / RDP'],
    '身份验证': ['身分驗證', 'Authentication', '認証', '인증', 'Autenticación'],
    '目标设备：{id} · E2E 加密通道': ['目標裝置：{id} · E2E 加密通道', 'Target: {id} · E2E Encrypted', '接続先：{id} · E2E 暗号化', '대상 기기: {id} · E2E 암호화', 'Destino: {id} · Canal cifrado E2E'],
    '输入一次性密码或固定密码': ['輸入一次性密碼或固定密碼', 'Enter one-time or permanent password', '一時または固定パスワードを入力', '일회용 또는 고정 비밀번호 입력', 'Introduce contraseña temporal o fija'],
    '此设备已记住密码，留空点击「立即连接」将使用已保存密码，或输入新密码覆盖': [
      '此裝置已記住密碼，留空點擊「立即連線」將使用已儲存密碼，或輸入新密碼覆蓋',
      'Password saved for this peer. Leave blank to connect with it, or enter a new password to override.',
      'パスワード保存済み。空欄のまま「今すぐ接続」で自動ログイン、または新しいパスワードで上書きできます。',
      '비밀번호가 저장된 기기입니다. 비워 두고 연결하면 저장된 비밀번호를 사용합니다.',
      'Contraseña guardada. Déjalo vacío para usarla o escribe una nueva.',
    ],
    '记住此设备密码': ['記住此裝置密碼', 'Remember password', 'パスワードを記憶', '이 기기 비밀번호 기억', 'Recordar contraseña'],
    '免密直接连接': ['免密直接連線', 'Connect without password', 'パスワードなしで接続', '비밀번호 없이 연결', 'Conectar sin clave'],
    '立即连接': ['立即連線', 'Connect Now', '今すぐ接続', '지금 연결', 'Conectar ahora'],
    '设置固定访问密码': ['設定固定存取密碼', 'Set Permanent Password', '固定アクセスパスワードを設定', '고정 접속 비밀번호 설정', 'Establecer contraseña fija'],
    '用于无人值守设备或常用主机免确认直连': ['用於無人值守裝置或常用主機免確認直連', 'For unattended access to your own machines', '無人アクセスや常用マシンへの直接接続用', '무인 접속 및 자주 쓰는 호스트 직결용', 'Para acceso desatendido a tus equipos'],
    '输入新固定密码（至少 6 位）': ['輸入新固定密碼（至少 6 位）', 'Enter new password (min 6 chars)', '新しい固定パスワード（6文字以上）', '새 고정 비밀번호 입력 (6자 이상)', 'Nueva contraseña (mín. 6 caracteres)'],
    '再次确认密码': ['再次確認密碼', 'Confirm password', 'パスワードを再入力', '비밀번호 다시 확인', 'Confirmar contraseña'],
    '固定密码长度至少为 6 位': ['固定密碼長度至少為 6 位', 'Password must be at least 6 characters', 'パスワードは6文字以上にしてください', '비밀번호는 최소 6자 이상이어야 합니다', 'La contraseña debe tener al menos 6 caracteres'],
    '两次输入的密码不一致': ['兩次輸入的密碼不一致', 'Passwords do not match', 'パスワードが一致しません', '비밀번호가 일치하지 않습니다', 'Las contraseñas no coinciden'],
    '保存中...': ['儲存中...', 'Saving...', '保存中...', '저장 중...', 'Guardando...'],
    '保存密码': ['儲存密碼', 'Save Password', 'パスワードを保存', '비밀번호 저장', 'Guardar contraseña'],
    '发现 SolunarDesk 新版本': ['發現 SolunarDesk 新版本', 'SolunarDesk Update Available', 'SolunarDesk の新バージョンがあります', 'SolunarDesk 새 버전 발견', 'Actualización disponible'],
    '暂不提醒': ['暫不提醒', 'Later', '後で', '나중에', 'Más tarde'],
    '前往 GitHub 下载': ['前往 GitHub 下載', 'Download on GitHub', 'GitHub でダウンロード', 'GitHub에서 다운로드', 'Descargar en GitHub'],

    // Settings Tabs & Sections
    '常规': ['一般', 'General', '一般', '일반', 'General'],
    '安全': ['安全性', 'Security', 'セキュリティ', '보안', 'Seguridad'],
    '网络': ['網路', 'Network', 'ネットワーク', '네트워크', 'Red'],
    '显示': ['顯示', 'Display', '表示', '디스플레이', 'Pantalla'],
    '关于': ['關於', 'About', '情報', '정보', 'Acerca de'],

    // Settings — General
    '基础与服务': ['基礎與服務', 'General & Service', '基本とサービス', '기본 및 서비스', 'General y servicio'],
    '外观主题': ['外觀主題', 'Appearance', '外観テーマ', '테마', 'Apariencia'],
    'Lunar 深色 / Solar 浅色 / 跟随系统': ['Lunar 深色 / Solar 淺色 / 跟隨系統', 'Lunar Dark / Solar Light / Follow System', 'Lunar ダーク / Solar ライト / システム', 'Lunar 다크 / Solar 라이트 / 시스템', 'Lunar Oscuro / Solar Claro / Sistema'],
    'Lunar 深色': ['Lunar 深色', 'Lunar Dark', 'Lunar ダーク', 'Lunar 다크', 'Lunar Oscuro'],
    'Solar 浅色': ['Solar 浅色', 'Solar Light', 'Solar ライト', 'Solar 라이트', 'Solar Claro'],
    '跟随系统': ['跟隨系統', 'Follow System', 'システム', '시스템 설정', 'Sistema'],
    '界面语言': ['介面語言', 'Language', '表示言語', '인터페이스 언어', 'Idioma'],
    '后台服务控制': ['背景服務控制', 'Background Service', 'バックグラウンドサービス', '백그라운드 서비스', 'Servicio en segundo plano'],
    '运行中 · 可通过左栏「允许被控」开关启停服务': ['執行中 · 可透過左欄「允許被控」開關控制', 'Running · Toggle incoming control in sidebar', '実行中 · サイドバーの「許可」スイッチで切替', '실행 중 · 왼쪽 패널의 제어 허용 스위치로 제어', 'Activo · Controla el acceso desde la barra lateral'],
    '重启服务': ['重啟服務', 'Restart Service', 'サービス再起動', '서비스 재시작', 'Reiniciar servicio'],
    '启用硬件编解码': ['啟用硬體編解碼', 'Hardware Codec', 'ハードウェアエンコード', '하드웨어 코덱 사용', 'Códec por hardware'],
    '音频与录制': ['音訊與錄製', 'Audio & Recording', 'オーディオと録画', '오디오 및 녹화', 'Audio y grabación'],
    '音频输出设备': ['音訊輸出裝置', 'Audio Output Device', 'オーディオ出力デバイス', '오디오 출력 장치', 'Dispositivo de audio'],
    '系统默认输出': ['系統預設輸出', 'System Default', 'システムデフォルト', '시스템 기본 출력', 'Predeterminado del sistema'],
    '会话自动录屏': ['工作階段自動錄影', 'Auto-Record Sessions', 'セッションを自動録画', '세션 자동 녹화', 'Grabar sesiones automáticamente'],
    '其他 (Other)': ['其他', 'Other', 'その他', '기타', 'Otros'],
    '关闭多个标签页前确认': ['關閉多個分頁前確認', 'Confirm before closing multiple tabs', '複数タブを閉じる前に確認', '여러 탭 닫기 전 확인', 'Confirmar al cerrar varias pestañas'],
    '允许远程工具栏停靠到任意窗口边缘': ['允許遠端工具列停靠到任意視窗邊緣', 'Allow toolbar docking to any edge', 'ツールバーを任意の端にドッキング', '툴바를 모든 창 가장자리에 도킹 허용', 'Permitir acoplar barra en cualquier borde'],
    '自适应码率': ['自適應位元率', 'Adaptive Bitrate (ABR)', 'アダプティブビットレート', '적응형 비트레이트', 'Tasa de bits adaptable'],
    '在新标签页中打开连接': ['在新分頁中開啟連線', 'Open new connections in tabs', '新しい接続をタブで開く', '새 연결을 탭에서 열기', 'Abrir nuevas conexiones en pestañas'],
    '端口转发复用同一连接': ['連接埠轉發複用同一連線', 'Multiplex port forwarding', 'ポート転送を同一接続で多重化', '포트 포워딩 단일 연결 다중화', 'Multiplexar reenvío de puertos'],
    '使用纹理渲染': ['使用紋理渲染', 'Use texture rendering', 'テクスチャレンダリングを使用', '텍스처 렌더링 사용', 'Usar renderizado por textura'],
    '启动时检查软件更新': ['啟動時檢查軟體更新', 'Check for updates on startup', '起動時にアップデートを確認', '시작 시 업데이트 확인', 'Buscar actualizaciones al iniciar'],
    '启用 TCP 打洞': ['啟用 TCP 打洞', 'Enable TCP hole punching', 'TCP ホールパンチングを有効化', 'TCP 홀펀칭 활성화', 'Activar TCP hole-punching'],
    '启用 UDP 打洞': ['啟用 UDP 打洞', 'Enable UDP hole punching', 'UDP ホールパンチングを有効化', 'UDP 홀펀칭 활성화', 'Activar UDP hole-punching'],
    '启用 IPv6 P2P 连接': ['啟用 IPv6 P2P 連線', 'Enable IPv6 P2P', 'IPv6 P2P 接続を有効化', 'IPv6 P2P 연결 활성화', 'Activar P2P IPv6'],
    '启用 WebRTC P2P 连接': ['啟用 WebRTC P2P 連線', 'Enable WebRTC P2P', 'WebRTC P2P 接続を有効化', 'WebRTC P2P 연결 활성화', 'Activar P2P WebRTC'],
    '在会话之间同步剪贴板': ['在工作階段之間同步剪貼簿', 'Sync clipboard across sessions', 'セッション間でクリップボードを同期', '세션 간 클립보드 동기화', 'Sincronizar portapapeles entre sesiones'],
    '主控会话期间保持屏幕常亮': ['主控工作階段期間保持螢幕常亮', 'Keep screen awake during outgoing sessions', '発信セッション中は画面をオンに保つ', '원격 제어 중 화면 꺼짐 방지', 'Mantener pantalla activa en sesiones salientes'],
    '连接结束时询问备注': ['連線結束時詢問備註', 'Ask for note after session', '接続終了時にメモを入力', '연결 종료 시 메모 묻기', 'Pedir nota al finalizar sesión'],
    '在主工具栏显示显示器切换按钮': ['在主工具列顯示顯示器切換按鈕', 'Show monitor switch on main toolbar', 'メインツールバーにモニター切替を表示', '메인 툴바에 모니터 전환 버튼 표시', 'Mostrar cambio de monitor en barra'],

    // Settings — Security
    '权限 (Permissions)': ['權限', 'Permissions', '権限', '권한', 'Permisos'],
    '权限预设': ['權限預設', 'Permission Preset', '権限プリセット', '권한 프리셋', 'Perfil de permisos'],
    '自定义或快速切换被控端允许的操作权限': ['自訂或快速切換被控端允許的操作權限', 'Customize or switch incoming control permissions', '被制御側で許可する操作権限を切替', '원격 접속 시 허용할 제어 권한 설정', 'Personaliza o cambia los permisos entrantes'],
    '自定义': ['自訂', 'Custom', 'カスタム', '사용자 지정', 'Personalizado'],
    '完全控制': ['完全控制', 'Full Access', 'フルコントロール', '전체 제어', 'Control total'],
    '仅查看': ['僅檢視', 'View Only', '表示のみ', '보기 전용', 'Solo ver'],
    '允许键盘与鼠标': ['允許鍵盤與滑鼠', 'Keyboard & Mouse', 'キーボードとマウスを許可', '키보드 및 마우스 허용', 'Teclado y ratón'],
    '允许剪贴板': ['允許剪貼簿', 'Clipboard', 'クリップボードを許可', '클립보드 허용', 'Portapapeles'],
    '允许文件传输': ['允許檔案傳輸', 'File Transfer', 'ファイル転送を許可', '파일 전송 허용', 'Transferencia de archivos'],
    '允许音频': ['允許音訊', 'Audio', 'オーディオを許可', '오디오 허용', 'Audio'],
    '允许摄像头': ['允許攝影機', 'Camera', 'カメラを許可', '카메라 허용', 'Cámara'],
    '允许终端': ['允許終端機', 'Terminal', 'ターミナルを許可', '터미널 허용', 'Terminal'],
    '允许 TCP 隧道': ['允許 TCP 隧道', 'TCP Tunnel', 'TCP トンネルを許可', 'TCP 터널 허용', 'Túnel TCP'],
    '允许远程重启': ['允許遠端重啟', 'Remote Restart', 'リモート再起動を許可', '원격 재시작 허용', 'Reinicio remoto'],
    '允许录制会话': ['允許錄製工作階段', 'Session Recording', 'セッション録画を許可', '세션 녹화 허용', 'Grabación de sesión'],
    '允许隐私模式': ['允許隱私模式', 'Privacy Mode', 'プライバシーモードを許可', '프라이버시 모드 허용', 'Modo privacidad'],
    '允许远程修改配置': ['允許遠端修改設定', 'Remote Config Modification', 'リモート設定変更を許可', '원격 설정 변경 허용', 'Modificar ajustes remotamente'],
    '密码 (Password)': ['密碼', 'Password', 'パスワード', '비밀번호', 'Contraseña'],
    '会话接受方式': ['工作階段接受方式', 'Session Approval', 'セッション承認方式', '세션 수락 방식', 'Aprobación de sesión'],
    '控制远程连接通过密码验证还是手动点击确认': ['控制遠端連線透過密碼驗證還是手動點擊確認', 'Approve incoming sessions by password or click', 'パスワード認証またはクリック承認を選択', '비밀번호 또는 클릭 승인 방식 선택', 'Aprobar conexiones por contraseña o clic'],
    '通过密码或点击接受会话': ['透過密碼或點擊接受工作階段', 'Accept via password or click', 'パスワードまたはクリックで承認', '비밀번호 또는 클릭으로 수락', 'Por contraseña o clic'],
    '仅通过密码接受会话': ['僅透過密碼接受工作階段', 'Accept via password only', 'パスワードのみで承認', '비밀번호로만 수락', 'Solo por contraseña'],
    '仅通过点击接受会话': ['僅透過點擊接受工作階段', 'Accept via click only', 'クリックのみで承認', '클릭으로만 수락', 'Solo por clic'],
    '使用一次性密码': ['使用一次性密碼', 'Use one-time password', 'ワンタイムパスワードを使用', '일회용 비밀번호 사용', 'Usar contraseña temporal'],
    '一次性密码长度': ['一次性密碼長度', 'One-time password length', 'ワンタイムパスワードの長さ', '일회용 비밀번호 길이', 'Longitud de contraseña temporal'],
    '纯数字一次性密码': ['純數字一次性密碼', 'Numeric-only one-time password', '数字のみのワンタイムパスワード', '숫자 전용 일회용 비밀번호', 'Solo números'],
    '使用固定密码': ['使用固定密碼', 'Use permanent password', '固定パスワードを使用', '고정 비밀번호 사용', 'Usar contraseña fija'],
    '用于无人值守或常用设备免确认直连': ['用於無人值守或常用裝置免確認直連', 'For unattended access without confirmation', '無人アクセスや常用端末への直接接続用', '무인 접속 및 자주 쓰는 기기 자동 수락', 'Para acceso desatendido sin confirmación'],
    '同时使用两种密码': ['同時使用兩種密碼', 'Use both passwords', '両方のパスワードを使用', '두 비밀번호 모두 사용', 'Usar ambas contraseñas'],
    '双因素验证 (2FA)': ['雙因素驗證 (2FA)', 'Two-Factor Auth (2FA)', '二要素認証 (2FA)', '2단계 인증 (2FA)', 'Autenticación 2FA'],
    '启用双因素验证': ['啟用雙因素驗證', 'Enable 2FA', '二要素認証を有効化', '2단계 인증 활성화', 'Activar 2FA'],
    '连接本机时需额外输入验证器 (TOTP) 动态码': ['連線本機時需額外輸入驗證器 (TOTP) 動態碼', 'Require TOTP code when connecting to this host', '接続時に認証アプリ (TOTP) コードを要求', '연결 시 인증 앱(TOTP) 코드 추가 입력', 'Requiere código TOTP al conectar'],
    '设备 ID (ID)': ['裝置 ID', 'Device ID', 'デバイス ID', '기기 ID', 'ID del dispositivo'],
    '修改 ID': ['修改 ID', 'Change ID', 'ID を変更', 'ID 변경', 'Cambiar ID'],
    '安全 (Security)': ['安全性', 'Security', 'セキュリティ', '보안', 'Seguridad'],
    '禁止局域网发现': ['禁止區域網路探索', 'Disable LAN discovery', 'LAN 検出を無効化', 'LAN 검색 비활성화', 'Desactivar detección LAN'],
    '允许直接 IP 访问': ['允許直接 IP 存取', 'Allow direct IP access', '直接 IP アクセスを許可', '직접 IP 접속 허용', 'Permitir acceso directo por IP'],
    '启用 IP 白名单': ['啟用 IP 白名單', 'Enable IP whitelist', 'IP ホワイトリストを有効化', 'IP 화이트리스트 활성화', 'Activar lista blanca IP'],
    '启用 ID 白名单': ['啟用 ID 白名單', 'Enable ID whitelist', 'ID ホワイトリストを有効化', 'ID 화이트리스트 활성화', 'Activar lista blanca ID'],
    '用户无操作时自动关闭接入会话': ['使用者無操作時自動關閉接入工作階段', 'Auto-disconnect idle incoming sessions', '無操作時に受信セッションを自動終了', '유휴 수신 세션 자동 종료', 'Desconectar sesiones inactivas'],
    '接入会话期间保持屏幕常亮': ['接入工作階段期間保持螢幕常亮', 'Keep screen awake during incoming sessions', '受信セッション中は画面をオンに保つ', '수신 세션 중 화면 꺼짐 방지', 'Mantener pantalla activa en sesiones entrantes'],

    // Settings — Network
    '自动模式（推荐网络设置）': ['自動模式（推薦網路設定）', 'Auto Mode (Recommended Network)', '自動モード（推奨ネットワーク設定）', '자동 모드 (권장 네트워크 설정)', 'Modo automático (red recomendada)'],
    '与左栏开关同步 · 当前由系统自动应用推荐网络模块与传输参数，修改下方任意项将自动切为手动模式': [
      '與左欄開關同步 · 目前由系統自動套用推薦網路模組與傳輸參數，修改下方任意項將自動切為手動模式',
      'Synced with sidebar · Using recommended transport; editing any field below switches to manual.',
      'サイドバーと同期 · 推奨設定を自動適用中。下の項目を変更すると手動モードになります。',
      '사이드바와 동기화 · 권장 전송 설정 적용 중. 아래 항목을 수정하면 수동 모드로 전환됩니다.',
      'Sincronizado con la barra lateral · Editar cualquier campo cambiará a modo manual.',
    ],
    '当前为手动配置 · 开启自动模式将一键恢复推荐网络模块与默认传输参数': [
      '目前為手動設定 · 開啟自動模式將一鍵恢復推薦網路模組與預設傳輸參數',
      'Manual config active · Enable Auto Mode to restore recommended transport defaults.',
      '手動設定中 · 自動モードをオンにすると推奨設定に戻ります。',
      '수동 설정 중 · 자동 모드를 켜면 권장 설정으로 복원됩니다.',
      'Configuración manual activa · Activa Modo automático para restaurar los valores recomendados.',
    ],
    '网络传输模块（可热拔插 · Hot-Swappable）': ['網路傳輸模組（可熱插拔）', 'Network Transport Kernel (Hot-Swappable)', 'ネットワーク転送モジュール（ホットスワップ）', '네트워크 전송 모듈 (핫스왑)', 'Módulo de transporte (intercambiable)'],
    '当前活跃网络模块': ['目前活躍網路模組', 'Active Network Module', '現在のネットワークモジュール', '현재 활성 네트워크 모듈', 'Módulo de red activo'],
    '热重载': ['熱重載', 'Hot Reload', 'ホットリロード', '핫 리로드', 'Recargar'],
    '加载外部模块': ['載入外部模組', 'Load External Plugin', '外部プラグイン読込', '외부 플러그인 불러오기', 'Cargar plugin'],
    '推荐 · 使用中': ['推薦 · 使用中', 'Recommended · Active', '推奨 · 使用中', '권장 · 사용 중', 'Recomendado · Activo'],
    '推荐': ['推薦', 'Recommended', '推奨', '권장', 'Recomendado'],
    '使用中': ['使用中', 'Active', '使用中', '사용 중', 'Activo'],
    '内置': ['內建', 'Built-in', '内蔵', '내장', 'Integrado'],
    '扩展': ['擴充', 'Plugin', '拡張', '확장', 'Extensión'],
    '网络配置 (Network)': ['網路設定', 'Network Configuration', 'ネットワーク設定', '네트워크 설정', 'Configuración de red'],
    'ID / 中继服务器 (ID/Relay server)': ['ID / 中繼伺服器', 'ID / Relay Server', 'ID / リレーサーバー', 'ID / 릴레이 서버', 'Servidor ID / Relay'],
    '配置当前模块的信令、中继与个人 API 地址': ['設定目前模組的信令、中繼與個人 API 位址', 'Configure self-hosted signal, relay & API endpoints', '自前シグナル・リレー・API サーバーを設定', '자체 호스팅 시그널·릴레이·API 주소 설정', 'Configura tus servidores de señal, relay y API'],
    '导入': ['匯入', 'Import', 'インポート', '가져오기', 'Importar'],
    '导出': ['匯出', 'Export', 'エクスポート', '내보내기', 'Exportar'],
    'ID 服务器 (hbbs)': ['ID 伺服器 (solunar-signal)', 'Signal Server (solunar-signal)', 'シグナルサーバー', '시그널 서버', 'Servidor de señal'],
    '中继服务器 (hbbr)': ['中繼伺服器 (Relay)', 'Relay Server', 'リレーサーバー', '릴레이 서버', 'Servidor relay'],
    'API 服务器': ['API 伺服器', 'API Server', 'API サーバー', 'API 서버', 'Servidor API'],
    '公钥 (Key)': ['公鑰 (Key)', 'Public Key', '公開鍵 (Key)', '공개 키 (Key)', 'Clave pública'],
    'SOCKS5 / HTTP(S) 代理': ['SOCKS5 / HTTP(S) 代理', 'SOCKS5 / HTTP(S) Proxy', 'SOCKS5 / HTTP(S) プロキシ', 'SOCKS5 / HTTP(S) 프록시', 'Proxy SOCKS5 / HTTP(S)'],
    '使用 WebSocket': ['使用 WebSocket', 'Use WebSocket', 'WebSocket を使用', 'WebSocket 사용', 'Usar WebSocket'],
    '允许不安全的 TLS 回退': ['允許不安全的 TLS 回退', 'Allow Insecure TLS Fallback', '安全でない TLS フォールバックを許可', '안전하지 않은 TLS 폴백 허용', 'Permitir TLS inseguro'],
    '禁用 UDP': ['停用 UDP', 'Disable UDP', 'UDP を無効化', 'UDP 비활성화', 'Desactivar UDP'],

    // Settings — Display & About
    '视图与画面编码': ['檢視與畫面編碼', 'View & Video Codec', '表示と映像コーデック', '보기 및 비디오 코덱', 'Vista y códec de vídeo'],
    '默认视图样式 (Default view style)': ['預設檢視樣式', 'Default View Style', 'デフォルト表示スタイル', '기본 보기 스타일', 'Estilo de vista'],
    '控制远程画面在窗口中的默认缩放方式': ['控制遠端畫面在視窗中的預設縮放方式', 'Control default scaling of remote display', 'リモート画面の既定スケーリングを設定', '원격 화면의 기본 크기 조절 방식', 'Escala predeterminada de la pantalla remota'],
    '原始比例': ['原始比例', 'Original', 'オリジナル', '원본 비율', 'Original'],
    '自适应比例': ['自適應比例', 'Adaptive', 'ウィンドウに合わせる', '창에 맞춤', 'Adaptativo'],
    '默认滚动样式 (Default scroll style)': ['預設捲動樣式', 'Default Scroll Style', 'デフォルトスクロール方式', '기본 스크롤 스타일', 'Estilo de desplazamiento'],
    '画面超出窗口时的滚动交互方式': ['畫面超出視窗時的捲動互動方式', 'Scrolling behavior when remote exceeds window', '画面がウィンドウを超えた際のスクロール方式', '화면이 창보다 클 때 스크롤 방식', 'Desplazamiento cuando excede la ventana'],
    '默认画质 (Default image quality)': ['預設畫質', 'Default Image Quality', 'デフォルト画質', '기본 화질', 'Calidad de imagen'],
    '画质优先': ['畫質優先', 'Best Quality', '画質優先', '화질 우선', 'Mejor calidad'],
    '均衡': ['均衡', 'Balanced', 'バランス', '균형', 'Equilibrado'],
    '响应优先': ['回應優先', 'Low Latency', '応答優先', '응답 우선', 'Baja latencia'],
    '默认帧率模式 (Frame rate mode)': ['預設幀率模式', 'Default Frame Rate Mode', 'デフォルトフレームレート', '기본 프레임 레이트 모드', 'Modo de FPS'],
    '随场景自动': ['隨場景自動', 'Auto', '自動', '자동', 'Auto'],
    '可变帧率 (VFR)': ['可變幀率 (VFR)', 'VFR', '可変 (VFR)', '가변 (VFR)', 'VFR'],
    '固定帧率 (CFR)': ['固定幀率 (CFR)', 'CFR', '固定 (CFR)', '고정 (CFR)', 'CFR'],
    '默认编解码器 (Default codec)': ['預設編解碼器', 'Default Codec', 'デフォルトコーデック', '기본 코덱', 'Códec predeterminado'],
    '输入与交互': ['輸入與互動', 'Input & Interaction', '入力と操作', '입력 및 상호작용', 'Entrada e interacción'],
    '默认触控板速度 (Default trackpad speed)': ['預設觸控板速度', 'Trackpad Speed', 'トラックパッド速度', '트랙패드 속도', 'Velocidad del trackpad'],
    '调整远程会话中触控板滚动与移动灵敏度': ['調整遠端工作階段中觸控板捲動與移動靈敏度', 'Adjust remote trackpad scroll & pointer sensitivity', 'トラックパッドのスクロール感度を調整', '원격 세션 트랙패드 스크롤 민감도 조정', 'Ajusta la sensibilidad del trackpad remoto'],
    '键盘模式 (Keyboard mode)': ['鍵盤模式', 'Keyboard Mode', 'キーボードモード', '키보드 모드', 'Modo de teclado'],
    'Map mode（键位映射）': ['Map mode（鍵位映射）', 'Map mode (Scancode)', 'Map モード（キー配置）', 'Map 모드 (키 매핑)', 'Modo Mapa (scancode)'],
    'Legacy mode（兼容模式）': ['Legacy mode（相容模式）', 'Legacy mode', 'Legacy モード（互換）', 'Legacy 모드 (호환)', 'Modo Legacy'],
    'Translate mode（字符翻译）': ['Translate mode（字元翻譯）', 'Translate mode', 'Translate モード（文字変換）', 'Translate 모드 (문자 번역)', 'Modo Traducción'],
    '其他默认选项 (Other default options)': ['其他預設選項', 'Other Default Options', 'その他のデフォルト設定', '기타 기본 옵션', 'Otras opciones predeterminadas'],
    '仅查看模式': ['僅檢視模式', 'View only', '表示のみモード', '보기 전용 모드', 'Solo ver'],
    '在工具栏显示显示器': ['在工具列顯示顯示器', 'Show monitors in toolbar', 'ツールバーにモニター表示', '툴바에 모니터 표시', 'Mostrar monitores en barra'],
    '折叠工具栏': ['摺疊工具列', 'Collapse toolbar', 'ツールバーを折りたたむ', '툴바 접기', 'Contraer barra'],
    '显示远程光标': ['顯示遠端游標', 'Show remote cursor', 'リモートカーソルを表示', '원격 커서 표시', 'Mostrar cursor remoto'],
    '跟随远程光标': ['跟隨遠端游標', 'Follow remote cursor', 'リモートカーソルを追従', '원격 커서 따라가기', 'Seguir cursor remoto'],
    '跟随远程窗口焦点': ['跟隨遠端視窗焦點', 'Follow remote focus', 'リモートフォーカスを追従', '원격 창 포커스 따라가기', 'Seguir foco remoto'],
    '缩放光标': ['縮放游標', 'Zoom cursor', 'カーソルを拡大縮小', '커서 크기 조절', 'Escalar cursor'],
    '显示画质监控': ['顯示畫質監控', 'Show quality monitor', '画質モニターを表示', '화질 모니터 표시', 'Mostrar monitor de calidad'],
    '静音': ['靜音', 'Mute audio', 'ミュート', '음소거', 'Silenciar'],
    '允许文件复制粘贴': ['允許檔案複製貼上', 'Allow file copy & paste', 'ファイルのコピー＆ペースト', '파일 복사/붙여넣기 허용', 'Permitir copiar/pegar archivos'],
    '禁用剪贴板': ['停用剪貼簿', 'Disable clipboard', 'クリップボードを無効化', '클립보드 비활성화', 'Desactivar portapapeles'],
    '会话结束后锁定屏幕': ['工作階段結束後鎖定螢幕', 'Lock screen after session', '終了時に画面をロック', '세션 종료 후 화면 잠금', 'Bloquear pantalla al salir'],
    '隐私模式': ['隱私模式', 'Privacy mode', 'プライバシーモード', '프라이버시 모드', 'Modo privacidad'],
    '真彩色 (4:4:4)': ['真彩色 (4:4:4)', 'True Color (4:4:4)', 'トゥルーカラー (4:4:4)', '트루 컬러 (4:4:4)', 'Color real (4:4:4)'],
    '反转鼠标滚轮': ['反轉滑鼠滾輪', 'Reverse mouse wheel', 'マウスホイールを反転', '마우스 휠 반전', 'Invertir rueda del ratón'],
    '交换鼠标左右键': ['交換滑鼠左右鍵', 'Swap left/right mouse', 'マウスの左右を入れ替え', '마우스 좌우 버튼 바꾸기', 'Intercambiar botones del ratón'],
    '以独立窗口显示各显示器': ['以獨立視窗顯示各顯示器', 'Individual windows per display', '各モニターを別ウィンドウで表示', '모니터별 개별 창으로 표시', 'Ventanas separadas por monitor'],
    '使用所有显示器进行远程会话': ['使用所有顯示器進行遠端工作階段', 'Use all local displays', 'すべてのモニターを使用', '모든 로컬 모니터 사용', 'Usar todas las pantallas'],
    '断开连接时保留终端会话': ['中斷連線時保留終端機工作階段', 'Keep terminal on disconnect', '切断時にターミナルを保持', '연결 해제 시 터미널 유지', 'Mantener terminal al desconectar'],
    '允许终端应用复制到剪贴板': ['允許終端機應用複製到剪貼簿', 'Allow terminal clipboard write', 'ターミナルのクリップボード書込を許可', '터미널 클립보드 쓰기 허용', 'Permitir portapapeles en terminal'],
    '打开日志': ['開啟日誌', 'Open Logs', 'ログを開く', '로그 열기', 'Abrir registros'],
    '检查更新': ['檢查更新', 'Check Updates', 'アップデート確認', '업데이트 확인', 'Buscar actualizaciones'],
    '检查中...': ['檢查中...', 'Checking...', '確認中...', '확인 중...', 'Buscando...'],

    // Remote Toolbar HUD
    '操作': ['操作', 'Actions', '操作', '작업', 'Acciones'],
    '键鼠': ['鍵鼠', 'Input', '入力', '입력', 'Entrada'],
    '聊天': ['聊天', 'Chat', 'チャット', '채팅', 'Chat'],
    '语音': ['語音', 'Voice', '通話', '음성', 'Voz'],
    '录屏': ['錄影', 'Record', '録画', '녹화', 'Grabar'],
    '停止': ['停止', 'Stop', '停止', '중지', 'Detener'],
    '断开': ['斷開', 'Disconnect', '切断', '연결 끊기', 'Desconectar'],
    '显示器': ['顯示器', 'Display', 'モニター', '모니터', 'Monitor'],
    '固定': ['固定', 'Pin', 'ピン留め', '고정', 'Fijar'],
    '固定工具栏': ['固定工具列', 'Pin Toolbar', 'ツールバーを固定', '툴바 고정', 'Fijar barra'],
    '取消固定': ['取消固定', 'Unpin', 'ピン留め解除', '고정 해제', 'Desfijar'],
    '全屏': ['全螢幕', 'Fullscreen', '全画面', '전체 화면', 'Pantalla completa'],
    '退出全屏': ['退出全螢幕', 'Exit Fullscreen', '全画面を終了', '전체 화면 종료', 'Salir de pantalla completa'],
    '折叠': ['摺疊', 'Collapse', '折りたたむ', '접기', 'Contraer'],
    '展开工具栏': ['展開工具列', 'Expand Toolbar', 'ツールバーを展開', '툴바 펼치기', 'Expandir barra'],
    '直连': ['直連', 'Direct', '直接', '직접', 'Directo'],
    '中转': ['中繼', 'Relay', 'リレー', '릴레이', 'Relay'],
    '端到端加密': ['端到端加密', 'E2E Encrypted', 'E2E 暗号化', 'E2E 암호화', 'Cifrado E2E'],
    '未加密': ['未加密', 'Unencrypted', '未暗号化', '암호화 안 됨', 'Sin cifrar'],

    // Connection Manager (--cm / server_page.dart)
    '等待连接...': ['等待連線...', 'Waiting for connection...', '接続を待機中...', '연결 대기 중...', 'Esperando conexión...'],
    '已断开': ['已中斷', 'Disconnected', '切断済み', '연결 끊김', 'Desconectado'],
    '请求控制你的设备...': ['請求控制你的裝置...', 'Requesting access to your device...', 'このデバイスへの接続を要求中...', '이 기기 제어를 요청 중...', 'Solicitando acceso a tu dispositivo...'],
    '已关闭': ['已關閉', 'Disabled', 'オフ', '꺼짐', 'Desactivado'],
    '允许锁定用户输入': ['允許鎖定使用者輸入', 'Block Local Input', 'ローカル入力のブロックを許可', '로컬 입력 차단 허용', 'Bloquear entrada local'],
    '权限控制': ['權限控制', 'Permissions', '権限管理', '권한 제어', 'Permisos'],
    '点击切换': ['點擊切換', 'Click to toggle', 'クリックで切替', '클릭하여 전환', 'Clic para cambiar'],
    '只读': ['唯讀', 'Read-only', '読み取り専用', '읽기 전용', 'Solo lectura'],
    '音频输入': ['音訊輸入', 'Audio Input', '音声入力', '오디오 입력', 'Entrada de audio'],
    '结束语音': ['結束語音', 'End Call', '通話終了', '통화 종료', 'Finalizar llamada'],
    '提升权限': ['提升權限', 'Elevate', '権限昇格', '권한 상승', 'Elevar'],
    '断开连接': ['中斷連線', 'Disconnect', '切断', '연결 해제', 'Desconectar'],

    // Network Kernel Switcher extras
    '原版 RustDesk 内核': ['原版 RustDesk 核心', 'Vanilla RustDesk Kernel', '標準 RustDesk カーネル', '오리지널 RustDesk 커널', 'Núcleo RustDesk original'],
    '选择插件动态库': ['選擇外掛動態函式庫', 'Select Plugin Library', 'プラグインライブラリを選択', '플러그인 라이브러리 선택', 'Seleccionar librería de plugin'],
    '恢复内置内核': ['恢復內建核心', 'Restore Built-in', '内蔵カーネルに戻す', '내장 커널로 복원', 'Restaurar integrado'],

    // Sidebar & Titlebar extras
    '「独立文件传输页」暂未生效（请在远程会话窗口中使用）': [
      '「獨立檔案傳輸頁」暫未生效（請在遠端工作階段視窗中使用）',
      'Standalone File Transfer page is not active yet (use inside a remote session)',
      '独立ファイル転送ページは未実装です（リモートセッション内でご使用ください）',
      '독립 파일 전송 페이지는 아직 지원되지 않습니다 (원격 세션 창에서 사용하세요)',
      'La página independiente de archivos aún no está activa (úsala en una sesión remota)',
    ],
    '「独立远程终端页」暂未生效（请在远程会话窗口中使用）': [
      '「獨立遠端終端機頁」暫未生效（請在遠端工作階段視窗中使用）',
      'Standalone Terminal page is not active yet (use inside a remote session)',
      '独立ターミナルページは未実装です（リモートセッション内でご使用ください）',
      '독립 원격 터미널 페이지는 아직 지원되지 않습니다 (원격 세션 창에서 사용하세요)',
      'La página independiente de terminal aún no está activa (úsala en una sesión remota)',
    ],
    '已复制本机 ID：{id}': ['已複製本機 ID：{id}', 'Copied Device ID: {id}', 'デバイス ID をコピーしました：{id}', '기기 ID 복사됨: {id}', 'ID copiado: {id}'],
    '已复制密码：{pw}': ['已複製密碼：{pw}', 'Copied password: {pw}', 'パスワードをコピーしました：{pw}', '비밀번호 복사됨: {pw}', 'Contraseña copiada: {pw}'],
    '终端 · Ubuntu 网关': ['終端機 · Ubuntu 閘道', 'Terminal · Ubuntu Gateway', 'ターミナル · Ubuntu ゲートウェイ', '터미널 · Ubuntu 게이트웨이', 'Terminal · Puerta Ubuntu'],
    '文件 · Win11 节点': ['檔案 · Win11 節點', 'Files · Win11 Node', 'ファイル · Win11 ノード', '파일 · Win11 노드', 'Archivos · Nodo Win11'],
    '模拟来电授权弹窗': ['模擬來電授權彈窗', 'Simulate Incoming Request', '着信承認ダイアログをテスト', '수신 요청 팝업 시뮬레이션', 'Simular solicitud entrante'],
    '直连就绪 · 14ms': ['直連就緒 · 14ms', 'Direct Ready · 14ms', '直接接続可 · 14ms', '직접 연결 준비 · 14ms', 'Directo listo · 14ms'],

    // HomeView toasts
    '「卡片快捷文件传输」暂未生效': ['「卡片快捷檔案傳輸」暫未生效', 'Quick file transfer from card is not active yet', 'カードのクイックファイル転送は未実装です', '카드 빠른 파일 전송은 아직 지원되지 않습니다', 'La transferencia rápida desde tarjeta aún no está activa'],
    '已打开 {name} 文件传输': ['已開啟 {name} 檔案傳輸', 'Opened file transfer for {name}', '{name} のファイル転送を開きました', '{name} 파일 전송을 열었습니다', 'Transferencia abierta para {name}'],
    '该快捷菜单项暂未生效，请先点击「连接桌面」': [
      '該快捷選單項暫未生效，請先點擊「連線桌面」',
      'This quick action is not active yet; please click Connect first',
      'このクイック項目は未実装です。先に「接続」をクリックしてください',
      '이 빠른 메뉴는 아직 지원되지 않습니다. 먼저「데스크톱 연결」을 누르세요',
      'Esta acción rápida aún no está activa; haz clic primero en Conectar',
    ],
    '已向 {id} 发送局域网唤醒包 (WoL)': ['已向 {id} 發送區域網路喚醒封包 (WoL)', 'Sent Wake-on-LAN packet to {id}', '{id} に Wake-on-LAN パケットを送信しました', '{id}에 Wake-on-LAN 패킷을 전송했습니다', 'Paquete Wake-on-LAN enviado a {id}'],
    '执行操作：{action} ({id})': ['執行操作：{action} ({id})', 'Action: {action} ({id})', '操作を実行：{action} ({id})', '작업 실행: {action} ({id})', 'Acción: {action} ({id})'],

    // Modals extras
    '请输入远程设备 ID 或局域网 IP': ['請輸入遠端裝置 ID 或區域網路 IP', 'Enter a remote device ID or LAN IP', 'リモートデバイス ID または LAN IP を入力してください', '원격 기기 ID 또는 LAN IP를 입력하세요', 'Introduce un ID remoto o IP local'],
    '当前仅支持「控制桌面」直连，其他模式暂未生效': [
      '目前僅支援「控制桌面」直連，其他模式暫未生效',
      'Only Remote Desktop mode is active; other modes are coming soon',
      '現在は「デスクトップ制御」のみ対応しています',
      '현재는「데스크톱 제어」만 지원되며 다른 모드는 준비 중입니다',
      'Solo el modo Escritorio remoto está activo por ahora',
    ],
    '已打开 {id} 文件传输': ['已開啟 {id} 檔案傳輸', 'Opened file transfer for {id}', '{id} のファイル転送を開きました', '{id} 파일 전송을 열었습니다', 'Transferencia abierta para {id}'],
    '已连接 {id} 远程终端': ['已連線 {id} 遠端終端機', 'Connected to terminal on {id}', '{id} のリモートターミナルに接続しました', '{id} 원격 터미널에 연결됨', 'Conectado al terminal de {id}'],
    '正在以 {mode} 模式连接 {id}...': ['正在以 {mode} 模式連線 {id}...', 'Connecting to {id} ({mode})...', '{mode} モードで {id} に接続中...', '{mode} 모드로 {id}에 연결 중...', 'Conectando a {id} en modo {mode}...'],
    '「{name}」快捷入口暂未生效': ['「{name}」快捷入口暫未生效', '"{name}" shortcut is not active yet', '「{name}」ショートカットは未実装です', '「{name}」바로가기는 아직 지원되지 않습니다', 'El acceso rápido "{name}" aún no está activo'],
    '键盘与鼠标': ['鍵盤與滑鼠', 'Keyboard & Mouse', 'キーボードとマウス', '키보드 및 마우스', 'Teclado y ratón'],
    '剪贴板同步': ['剪貼簿同步', 'Clipboard Sync', 'クリップボード同期', '클립보드 동기화', 'Sincronizar portapapeles'],
    '远程音频': ['遠端音訊', 'Remote Audio', 'リモートオーディオ', '원격 오디오', 'Audio remoto'],
    '远程重启': ['遠端重啟', 'Remote Restart', 'リモート再起動', '원격 재시작', 'Reinicio remoto'],
    '收到远程连接请求': ['收到遠端連線請求', 'Incoming Connection Request', 'リモート接続リクエスト', '원격 연결 요청 수신', 'Solicitud de conexión entrante'],
    '请求控制你的桌面 · 请核对来访设备与权限': [
      '請求控制你的桌面 · 請核對來訪裝置與權限',
      'Requesting control of your desktop · Verify peer & permissions',
      'デスクトップの制御を要求しています · デバイスと権限を確認してください',
      '데스크톱 제어를 요청했습니다 · 기기와 권한을 확인하세요',
      'Solicita controlar tu escritorio · Verifica equipo y permisos',
    ],
    'ID 604 118 920 · 192.168.1.18 (局域网直连)': [
      'ID 604 118 920 · 192.168.1.18 (區域網路直連)',
      'ID 604 118 920 · 192.168.1.18 (LAN Direct)',
      'ID 604 118 920 · 192.168.1.18 (LAN 直接接続)',
      'ID 604 118 920 · 192.168.1.18 (LAN 직접 연결)',
      'ID 604 118 920 · 192.168.1.18 (LAN directo)',
    ],
    '拒绝': ['拒絕', 'Decline', '拒否', '거절', 'Rechazar'],
    '允许': ['允許', 'Accept', '許可', '허용', 'Aceptar'],
    '已允许普通权限连接': ['已允許普通權限連線', 'Accepted connection with standard permissions', '標準権限で接続を許可しました', '일반 권한으로 연결을 허용했습니다', 'Conexión aceptada con permisos estándar'],
    '允许并提权': ['允許並提權', 'Accept & Elevate', '管理者権限で許可', '관리자 권한으로 허용', 'Aceptar y elevar'],
    '已允许连接并授予管理员权限': ['已允許連線並授予管理員權限', 'Accepted connection with elevated permissions', '管理者権限で接続を許可しました', '관리자 권한을 부여하여 연결을 허용했습니다', 'Conexión aceptada con permisos de administrador'],

    // Settings extras
    '「重启后台服务」暂未生效': ['「重啟背景服務」暫未生效', 'Restart background service is not active yet', 'サービス再起動は未実装です', '백그라운드 서비스 재시작은 아직 지원되지 않습니다', 'Reiniciar servicio aún no está activo'],
    'Mac Studio 扬声器': ['Mac Studio 揚聲器', 'Mac Studio Speakers', 'Mac Studio スピーカー', 'Mac Studio 스피커', 'Altavoces Mac Studio'],
    '外接音频接口': ['外接音訊介面', 'External Audio Interface', '外部オーディオインターフェース', '외부 오디오 인터페이스', 'Interfaz de audio externa'],
    '「音频输出设备选择」暂未生效': ['「音訊輸出裝置選擇」暫未生效', 'Audio output selection is not active yet', 'オーディオ出力選択は未実装です', '오디오 출력 장치 선택은 아직 지원되지 않습니다', 'Selección de audio aún no está activa'],
    '保存目录：~/Movies/SolunarDesk': ['儲存目錄：~/Movies/SolunarDesk', 'Save directory: ~/Movies/SolunarDesk', '保存先：~/Movies/SolunarDesk', '저장 경로: ~/Movies/SolunarDesk', 'Carpeta: ~/Movies/SolunarDesk'],
    '「双因素验证 (2FA)」暂未生效': ['「雙因素驗證 (2FA)」暫未生效', 'Two-Factor Auth (2FA) is not active yet', '二要素認証 (2FA) は未実装です', '2단계 인증(2FA)은 아직 지원되지 않습니다', '2FA aún no está activo'],
    '当前本机 ID：{id}': ['目前本機 ID：{id}', 'Current Device ID: {id}', '現在のデバイス ID：{id}', '현재 기기 ID: {id}', 'ID actual: {id}'],
    '「修改本机设备 ID」暂未生效': ['「修改本機裝置 ID」暫未生效', 'Change Device ID is not active yet', 'デバイス ID 変更は未実装です', '기기 ID 변경은 아직 지원되지 않습니다', 'Cambiar ID aún no está activo'],
    '已修改自定义网络地址（自动模式已关闭）': [
      '已修改自訂網路位址（自動模式已關閉）',
      'Custom network address modified (Auto Mode turned off)',
      'カスタムネットワーク設定を変更しました（自動モードをオフにしました）',
      '사용자 네트워크 주소가 변경되었습니다 (자동 모드 꺼짐)',
      'Dirección de red modificada (Modo automático desactivado)',
    ],
    '当前内核：{kernel}': ['目前核心：{kernel}', 'Active kernel: {kernel}', '現在のカーネル：{kernel}', '현재 커널: {kernel}', 'Núcleo activo: {kernel}'],
    '「选择外部动态库文件」暂未生效': ['「選擇外部動態函式庫檔案」暫未生效', 'External plugin picker is not active yet', '外部プラグイン選択は未実装です', '외부 동적 라이브러리 선택은 아직 지원되지 않습니다', 'Selector de plugin aún no está activo'],
    '0-RTT 低延迟多路径传输与弱网抗丢包': [
      '0-RTT 低延遲多路徑傳輸與弱網抗丟包',
      '0-RTT low-latency multipath transport with packet-loss resilience',
      '0-RTT 低遅延マルチパス転送とパケットロス耐性',
      '0-RTT 저지연 다중 경로 전송 및 약한 네트워크 손실 복구',
      'Transporte multitrayecto 0-RTT resistente a pérdida de paquetes',
    ],
    'RustDesk 原生': ['RustDesk 原生', 'RustDesk Native', 'RustDesk ネイティブ', 'RustDesk 네이티브', 'RustDesk Nativo'],
    '兼容标准 hbbs / hbbr 协议与现有节点': [
      '相容標準 hbbs / hbbr 協定與現有節點',
      'Compatible with standard hbbs / hbbr protocol & existing nodes',
      '標準 hbbs / hbbr プロトコルおよび既存ノードと互換',
      '표준 hbbs / hbbr 프로토콜 및 기존 노드와 호환',
      'Compatible con el protocolo hbbs / hbbr estándar',
    ],
    '自定义插件': ['自訂外掛', 'Custom Plugin', 'カスタムプラグイン', '사용자 플러그인', 'Plugin personalizado'],
    '挂载外部动态库实现私有隧道或内网穿透': [
      '掛載外部動態函式庫實現私有隧道或內網穿透',
      'Load external dynamic library for private tunnels or NAT traversal',
      '外部ダイナミックライブラリを読み込み独自トンネルを実現',
      '외부 동적 라이브러리를 로드해 사설 터널 또는 NAT 통과 구현',
      'Carga una librería externa para túneles privados o NAT',
    ],
    '「从剪贴板导入服务器配置」暂未生效': ['「從剪貼簿匯入伺服器設定」暫未生效', 'Import server config from clipboard is not active yet', 'クリップボードからの設定インポートは未実装です', '클립보드에서 서버 설정 가져오기는 아직 지원되지 않습니다', 'Importar configuración aún no está activo'],
    '「导出服务器配置」暂未生效': ['「匯出伺服器設定」暫未生效', 'Export server config is not active yet', 'サーバー設定のエクスポートは未実装です', '서버 설정 내보내기는 아직 지원되지 않습니다', 'Exportar configuración aún no está activo'],
    '例如 socks5://127.0.0.1:7890': ['例如 socks5://127.0.0.1:7890', 'e.g. socks5://127.0.0.1:7890', '例：socks5://127.0.0.1:7890', '예: socks5://127.0.0.1:7890', 'Ej.: socks5://127.0.0.1:7890'],
    'Use WebSocket · 通过 WS/WSS 隧道穿透受限网络': [
      'Use WebSocket · 透過 WS/WSS 隧道穿透受限網路',
      'Tunnel through restricted networks via WS/WSS',
      'WS/WSS トンネル経由で制限ネットワークを通過',
      'WS/WSS 터널을 통해 제한된 네트워크 통과',
      'Túnel a través de redes restringidas mediante WS/WSS',
    ],
    'Allow insecure TLS fallback · 仅在自签名或旧环境需要时开启': [
      'Allow insecure TLS fallback · 僅在自簽名或舊環境需要時開啟',
      'Enable only for self-signed certificates or legacy environments',
      '自己署名証明書または旧環境が必要な場合のみ有効化',
      '자체 서명 인증서나 구형 환경에서만 활성화하세요',
      'Activar solo para certificados autofirmados o entornos antiguos',
    ],
    'Disable UDP · 强制仅使用 TCP 进行信令与传输': [
      'Disable UDP · 強制僅使用 TCP 進行信令與傳輸',
      'Force TCP-only signaling and transport',
      'シグナリングと転送を TCP のみに強制',
      '시그널링과 전송에 TCP만 강제 사용',
      'Forzar solo TCP para señalización y transporte',
    ],
    '按场景自动在 VFR（省流按需帧）与 CFR（恒定帧率）间切换': [
      '依場景自動在 VFR（省流按需幀）與 CFR（恆定幀率）間切換',
      'Automatically switch between VFR (bandwidth-saving) and CFR (constant FPS)',
      'シーンに応じて VFR（省帯域）と CFR（固定フレームレート）を自動切替',
      '장면에 따라 VFR(대역폭 절약)과 CFR(고정 프레임) 자동 전환',
      'Cambia automáticamente entre VFR (ahorro) y CFR (FPS constantes)',
    ],
    '「VFR / CFR 帧率模式」暂未生效': ['「VFR / CFR 幀率模式」暫未生效', 'VFR / CFR frame rate mode is not active yet', 'VFR / CFR フレームレートモードは未実装です', 'VFR / CFR 프레임 레이트 모드는 아직 지원되지 않습니다', 'El modo VFR / CFR aún no está activo'],
    '面向 Win10 (2024+ x64) & macOS 14+ (ARM) 全新重构': [
      '面向 Win10 (2024+ x64) & macOS 14+ (ARM) 全新重構',
      'Rebuilt from the ground up for Win10 (x64) & macOS 14+ (ARM)',
      'Win10 (x64) & macOS 14+ (ARM) 向けに全面再設計',
      'Win10 (x64) 및 macOS 14+ (ARM)용으로 새롭게 재설계',
      'Rediseñado para Win10 (x64) y macOS 14+ (ARM)',
    ],
    '「打开本地日志目录」暂未生效': ['「開啟本機日誌目錄」暫未生效', 'Open local logs directory is not active yet', 'ローカルログフォルダを開く機能は未実装です', '로컬 로그 폴더 열기는 아직 지원되지 않습니다', 'Abrir carpeta de registros aún no está activo'],
    '更新 {tag}': ['更新 {tag}', 'Update {tag}', '更新 {tag}', '업데이트 {tag}', 'Actualizar {tag}'],

    // RemoteView (Demo HUD & Popovers)
    '隐私模式已开启 · 对方物理屏幕已黑屏': ['隱私模式已開啟 · 對方實體螢幕已黑屏', 'Privacy Mode Active · Remote display blanked', 'プライバシーモード有効 · 相手の画面を暗転中', '프라이버시 모드 켜짐 · 원격 물리 화면 꺼짐', 'Modo privacidad activo · Pantalla remota apagada'],
    '串流画质': ['串流畫質', 'Quality', '画質', '화질', 'Calidad'],
    '键鼠手柄': ['鍵鼠手把', 'Input', '入力', '입력장치', 'Entrada'],
    '终端': ['終端機', 'Terminal', 'ターミナル', '터미널', 'Terminal'],
    '已静音远程音频': ['已靜音遠端音訊', 'Remote audio muted', 'リモート音声をミュートしました', '원격 오디오 음소거됨', 'Audio remoto silenciado'],
    '已开启远程音频': ['已開啟遠端音訊', 'Remote audio unmuted', 'リモート音声をオンにしました', '원격 오디오 켜짐', 'Audio remoto activado'],
    '已截取远程屏幕并存入剪贴板': ['已擷取遠端螢幕並存入剪貼簿', 'Screenshot copied to clipboard', 'スクリーンショットをクリップボードにコピーしました', '원격 화면을 캡처해 클립보드에 복사했습니다', 'Captura copiada al portapapeles'],
    '开始录制远程会话': ['開始錄製遠端工作階段', 'Started session recording', 'セッション録画を開始しました', '원격 세션 녹화를 시작했습니다', 'Grabación de sesión iniciada'],
    '录屏已保存至 ~/Movies/SolunarDesk': ['錄影已儲存至 ~/Movies/SolunarDesk', 'Recording saved to ~/Movies/SolunarDesk', '録画を ~/Movies/SolunarDesk に保存しました', '녹화가 ~/Movies/SolunarDesk에 저장되었습니다', 'Grabación guardada en ~/Movies/SolunarDesk'],
    '已断开远程会话': ['已中斷遠端工作階段', 'Disconnected remote session', 'リモートセッションを切断しました', '원격 세션 연결이 해제되었습니다', 'Sesión remota desconectada'],
    '串流遥测与管线耗时': ['串流遙測與管線耗時', 'Stream Telemetry & Pipeline Latency', 'ストリーム計測・パイプライン遅延', '스트림 텔레메트리 및 파이프라인 지연', 'Telemetría y latencia del stream'],
    '采集': ['擷取', 'Capture', 'キャプチャ', '캡처', 'Captura'],
    '编码': ['編碼', 'Encode', 'エンコード', '인코딩', 'Codif.'],
    '解码': ['解碼', 'Decode', 'デコード', '디코딩', 'Decodif.'],
    '帧率模式': ['幀率模式', 'Frame Rate Mode', 'フレームレートモード', '프레임 레이트 모드', 'Modo de FPS'],
    '可变帧率 (VFR · 省流)': ['可變幀率 (VFR · 省流)', 'Variable (VFR · Save BW)', '可変 (VFR · 省帯域)', '가변 (VFR · 절약)', 'Variable (VFR)'],
    '固定帧率 (CFR · 恒定)': ['固定幀率 (CFR · 恆定)', 'Constant (CFR · Smooth)', '固定 (CFR · 安定)', '고정 (CFR · 일정)', 'Constante (CFR)'],
    '端到端总延迟': ['端到端總延遲', 'End-to-End Latency', 'エンドツーエンド遅延', '종단 간 총 지연', 'Latencia total E2E'],
    '帧率 / 丢帧率': ['幀率 / 掉幀率', 'FPS / Frame Drop', 'FPS / フレームドロップ', 'FPS / 프레임 드롭', 'FPS / Pérdida'],
    '实时 {live} / 上限 {max} fps · 0.0%': ['即時 {live} / 上限 {max} fps · 0.0%', 'Live {live} / Max {max} fps · 0.0%', '現在 {live} / 上限 {max} fps · 0.0%', '실시간 {live} / 최대 {max} fps · 0.0%', '{live} / Máx. {max} fps · 0.0%'],
    '恒定 {fps}.0 fps · 0.0%': ['恆定 {fps}.0 fps · 0.0%', 'Constant {fps}.0 fps · 0.0%', '固定 {fps}.0 fps · 0.0%', '고정 {fps}.0 fps · 0.0%', 'Constante {fps}.0 fps · 0.0%'],
    '硬件管线': ['硬體管線', 'Hardware Pipeline', 'ハードウェアパイプライン', '하드웨어 파이프라인', 'Pipeline hardware'],
    '分辨率 / 实时码率': ['解析度 / 即時位元率', 'Resolution / Bitrate', '解像度 / ビットレート', '해상도 / 실시간 비트레이트', 'Resolución / Bitrate'],
    '画面常驻性能浮层 (HUD)': ['畫面常駐效能浮層 (HUD)', 'Always-on Performance HUD', 'パフォーマンス HUD を常時表示', '성능 오버레이(HUD) 항상 표시', 'HUD de rendimiento fijo'],
    '已开启画面常驻性能浮层': ['已開啟畫面常駐效能浮層', 'Performance HUD enabled', 'パフォーマンス HUD を表示しました', '성능 오버레이를 켰습니다', 'HUD de rendimiento activado'],
    '已隐藏性能浮层': ['已隱藏效能浮層', 'Performance HUD hidden', 'パフォーマンス HUD を非表示にしました', '성능 오버레이를 숨겼습니다', 'HUD de rendimiento oculto'],
    '办公节能': ['辦公節能', 'Office', '省電力', '사무 절전', 'Oficina'],
    '剪辑 4:4:4': ['剪輯 4:4:4', 'Editing 4:4:4', '編集 4:4:4', '편집 4:4:4', 'Edición 4:4:4'],
    '游戏低延迟': ['遊戲低延遲', 'Gaming', 'ゲーム低遅延', '게임 저지연', 'Juegos'],
    '串流与画质': ['串流與畫質', 'Streaming & Quality', 'ストリーミングと画質', '스트리밍 및 화질', 'Streaming y calidad'],
    'VFR 省流': ['VFR 省流', 'VFR Eco', 'VFR 省帯域', 'VFR 절약', 'VFR Eco'],
    'CFR 恒定': ['CFR 恆定', 'CFR Smooth', 'CFR 固定', 'CFR 고정', 'CFR Fijo'],
    '场景预设（自动匹配帧率模式与码率）': ['場景預設（自動匹配幀率模式與位元率）', 'Scene Presets (auto-matches FPS mode & bitrate)', 'シーンプリセット（FPS モードとビットレートを自動設定）', '장면 프리셋 (FPS 모드 및 비트레이트 자동 설정)', 'Perfiles (ajusta FPS y bitrate automáticamente)'],
    '画面静止时自动降帧省流量，动态操作最高至帧率上限（RustDesk 风格）': [
      '畫面靜止時自動降幀省流量，動態操作最高至幀率上限（RustDesk 風格）',
      'Drops FPS on static screens to save bandwidth; ramps up on motion (RustDesk style)',
      '静止時はフレームを落として省帯域化、操作時は上限まで引き上げます',
      '정지 화면에서 프레임을 낮춰 대역폭을 절약하고 움직일 때 최대치로 동작합니다',
      'Reduce FPS en pantallas estáticas y sube al máximo al interactuar',
    ],
    '恒定帧率持续推流，消除帧间隔抖动，适合游戏与剪辑（Moonlight 风格）': [
      '恆定幀率持續推流，消除幀間隔抖動，適合遊戲與剪輯（Moonlight 風格）',
      'Streams at constant FPS to eliminate frame pacing jitter (Moonlight style)',
      '一定フレームレートで配信しジッターを抑制（ゲーム・編集向け）',
      '일정한 프레임으로 전송해 지터를 제거합니다 (게임·편집에 적합)',
      'Transmite a FPS constantes sin tirones, ideal para juegos y edición',
    ],
    '帧率上限': ['幀率上限', 'Max FPS', '最大 FPS', '최대 FPS', 'FPS máximos'],
    '目标帧率': ['目標幀率', 'Target FPS', '目標 FPS', '목표 FPS', 'FPS objetivo'],
    '码率上限': ['位元率上限', 'Max Bitrate', '最大ビットレート', '최대 비트레이트', 'Bitrate máximo'],
    '视频编码': ['視訊編碼', 'Video Codec', 'ビデオコーデック', '비디오 코덱', 'Códec de vídeo'],
    '自动': ['自動', 'Auto', '自動', '자동', 'Auto'],
    '已切换视频编码：{codec}': ['已切換視訊編碼：{codec}', 'Switched video codec to {codec}', 'ビデオコーデックを {codec} に切替ました', '비디오 코덱 변경: {codec}', 'Códec cambiado a {codec}'],
    'HDR10 高动态范围': ['HDR10 高動態範圍', 'HDR10 High Dynamic Range', 'HDR10 ハイダイナミックレンジ', 'HDR10 하이 다이내믹 레인지', 'HDR10 Alto rango dinámico'],
    '已开启 HDR10': ['已開啟 HDR10', 'HDR10 enabled', 'HDR10 を有効にしました', 'HDR10 켜짐', 'HDR10 activado'],
    '已关闭 HDR10': ['已關閉 HDR10', 'HDR10 disabled', 'HDR10 を無効にしました', 'HDR10 꺼짐', 'HDR10 desactivado'],
    '真彩色无损色度 (YUV 4:4:4)': ['真彩色無損色度 (YUV 4:4:4)', 'True Color (YUV 4:4:4)', 'トゥルーカラー (YUV 4:4:4)', '트루 컬러 무손실 색도 (YUV 4:4:4)', 'Color real (YUV 4:4:4)'],
    '已开启 YUV 4:4:4': ['已開啟 YUV 4:4:4', 'YUV 4:4:4 enabled', 'YUV 4:4:4 を有効にしました', 'YUV 4:4:4 켜짐', 'YUV 4:4:4 activado'],
    '已关闭 YUV 4:4:4': ['已關閉 YUV 4:4:4', 'YUV 4:4:4 disabled', 'YUV 4:4:4 を無効にしました', 'YUV 4:4:4 꺼짐', 'YUV 4:4:4 desactivado'],
    '远程显示器 (2 块物理屏)': ['遠端顯示器 (2 塊實體螢幕)', 'Remote Displays (2 physical)', 'リモートモニター (2 台)', '원격 모니터 (물리 화면 2개)', 'Monitores remotos (2 físicos)'],
    '显示器 1（主）': ['顯示器 1（主）', 'Display 1 (Primary)', 'モニター 1（メイン）', '모니터 1 (주 화면)', 'Monitor 1 (Principal)'],
    '已切换至显示器 1': ['已切換至顯示器 1', 'Switched to Display 1', 'モニター 1 に切り替えました', '모니터 1로 전환했습니다', 'Cambiado a Monitor 1'],
    '显示器 2': ['顯示器 2', 'Display 2', 'モニター 2', '모니터 2', 'Monitor 2'],
    '已切换至显示器 2': ['已切換至顯示器 2', 'Switched to Display 2', 'モニター 2 に切り替えました', '모니터 2로 전환했습니다', 'Cambiado a Monitor 2'],
    '全部显示器': ['全部顯示器', 'All Displays', 'すべてのモニター', '모든 모니터', 'Todos los monitores'],
    '已合并显示全部显示器': ['已合併顯示全部顯示器', 'Showing all displays', 'すべてのモニターを表示中', '모든 모니터를 함께 표시합니다', 'Mostrando todos los monitores'],
    '+ 虚拟显示器': ['+ 虛擬顯示器', '+ Virtual Display', '+ 仮想モニター', '+ 가상 모니터', '+ Monitor virtual'],
    '移除虚拟屏': ['移除虛擬螢幕', 'Remove Virtual', '仮想モニター削除', '가상 모니터 제거', 'Quitar virtual'],
    '被控端防窥屏': ['被控端防窺螢幕', 'Host Privacy Screen', 'ホストプライバシー画面', '호스트 프라이버시 화면', 'Pantalla de privacidad'],
    '已创建远程虚拟显示器': ['已建立遠端虛擬顯示器', 'Created virtual display', '仮想モニターを作成しました', '원격 가상 모니터를 생성했습니다', 'Monitor virtual creado'],
    '远程控制操作': ['遠端控制操作', 'Remote Actions', 'リモート操作', '원격 제어 작업', 'Acciones remotas'],
    '锁定屏幕': ['鎖定螢幕', 'Lock Screen', '画面をロック', '화면 잠금', 'Bloquear pantalla'],
    '剪贴板模拟键入': ['剪貼簿模擬鍵入', 'Type Clipboard', 'クリップボードを入力', '클립보드 입력', 'Escribir portapapeles'],
    '交换控制方': ['交換控制方', 'Switch Sides', '制御側を交代', '제어 방향 전환', 'Intercambiar lados'],
    '请求提权 (UAC)': ['請求提權 (UAC)', 'Request Elevation (UAC)', '権限昇格を要求 (UAC)', '관리자 권한 요청 (UAC)', 'Solicitar elevación (UAC)'],
    '白板批注': ['白板批註', 'Whiteboard', 'ホワイトボード', '화이트보드 주석', 'Pizarra'],
    '强制刷新画面': ['強制重新整理畫面', 'Force Refresh', '画面を強制更新', '화면 강제 새로고침', 'Forzar refresco'],
    '重启远程设备': ['重啟遠端裝置', 'Restart Remote', 'リモートを再起動', '원격 기기 재시작', 'Reiniciar equipo'],
    '已执行：{act}': ['已執行：{act}', 'Executed: {act}', '実行しました：{act}', '실행됨: {act}', 'Ejecutado: {act}'],
    '隐私模式（对方黑屏）': ['隱私模式（對方黑屏）', 'Privacy Mode (Blank remote screen)', 'プライバシーモード（相手画面を暗転）', '프라이버시 모드 (상대 화면 끄기)', 'Modo privacidad (pantalla negra)'],
    '已开启隐私模式（对方黑屏）': ['已開啟隱私模式（對方黑屏）', 'Privacy Mode enabled', 'プライバシーモードを有効にしました', '프라이버시 모드를 켰습니다', 'Modo privacidad activado'],
    '已关闭隐私模式': ['已關閉隱私模式', 'Privacy Mode disabled', 'プライバシーモードを無効にしました', '프라이버시 모드를 껐습니다', 'Modo privacidad desactivado'],
    '键鼠与手柄输入': ['鍵鼠與手把輸入', 'Mouse, Keyboard & Gamepad', 'キーボード・マウス・ゲームパッド', '키보드·마우스·게임패드 입력', 'Teclado, ratón y mando'],
    '相对鼠标锁定（游戏模式）': ['相對滑鼠鎖定（遊戲模式）', 'Relative Mouse Lock (Gaming)', '相対マウスロック（ゲームモード）', '상대 마우스 잠금 (게임 모드)', 'Bloqueo relativo de ratón (Juegos)'],
    '已开启相对鼠标锁定': ['已開啟相對滑鼠鎖定', 'Relative mouse lock enabled', '相対マウスロックを有効にしました', '상대 마우스 잠금 켜짐', 'Bloqueo relativo activado'],
    '已关闭相对鼠标锁定': ['已關閉相對滑鼠鎖定', 'Relative mouse lock disabled', '相対マウスロックを無効にしました', '상대 마우스 잠금 꺼짐', 'Bloqueo relativo desactivado'],
    '手柄透传 (Xbox / DualSense)': ['手把透傳 (Xbox / DualSense)', 'Gamepad Passthrough (Xbox / DualSense)', 'ゲームパッドパススルー (Xbox / DualSense)', '게임패드 패스스루 (Xbox / DualSense)', 'Mando passthrough (Xbox / DualSense)'],
    '已开启手柄透传': ['已開啟手把透傳', 'Gamepad passthrough enabled', 'ゲームパッドパススルーを有効にしました', '게임패드 패스스루 켜짐', 'Mando passthrough activado'],
    '已关闭手柄透传': ['已關閉手把透傳', 'Gamepad passthrough disabled', 'ゲームパッドパススルーを無効にしました', '게임패드 패스스루 꺼짐', 'Mando passthrough desactivado'],
    '会话聊天': ['工作階段聊天', 'Session Chat', 'セッションチャット', '세션 채팅', 'Chat de sesión'],
    '语音通话': ['語音通話', 'Voice Call', '音声通話', '음성 통화', 'Llamada de voz'],
    '正在发起端到端加密语音通话...': ['正在發起端到端加密語音通話...', 'Starting E2E encrypted voice call...', 'E2E 暗号化音声通話を開始中...', 'E2E 암호화 음성 통화 연결 중...', 'Iniciando llamada de voz cifrada E2E...'],
    '发送消息给对方...': ['傳送訊息給對方...', 'Send a message...', 'メッセージを送信...', '메시지를 입력하세요...', 'Enviar un mensaje...'],
    '发送': ['傳送', 'Send', '送信', '전송', 'Enviar'],

    // FilesView & TerminalView (Demo)
    '文件传输 · Win11 渲染节点 01': ['檔案傳輸 · Win11 算繪節點 01', 'File Transfer · Win11 Render Node 01', 'ファイル転送 · Win11 レンダーノード 01', '파일 전송 · Win11 렌더 노드 01', 'Transferencia · Nodo Win11 01'],
    'P2P 直连 · 42.8 MB/s': ['P2P 直連 · 42.8 MB/s', 'P2P Direct · 42.8 MB/s', 'P2P 直接接続 · 42.8 MB/s', 'P2P 직접 연결 · 42.8 MB/s', 'P2P Directo · 42.8 MB/s'],
    '选中文件后点击中间传输箭头，支持断点续传与目录批量同步': [
      '選中檔案後點擊中間傳輸箭頭，支援斷點續傳與目錄批次同步',
      'Select files and click the center arrows; supports resumable transfers & folder sync',
      'ファイルを選択して中央の矢印をクリック（レジューム・フォルダ同期対応）',
      '파일을 선택하고 가운데 화살표를 누르세요 (이어받기 및 폴더 동기화 지원)',
      'Selecciona archivos y pulsa las flechas centrales (reanudable y sincronización)',
    ],
    '切回远程桌面': ['切回遠端桌面', 'Back to Desktop', 'デスクトップへ戻る', '원격 데스크톱으로', 'Volver al escritorio'],
    '摄像头': ['攝影機', 'Camera', 'カメラ', '카메라', 'Cámara'],
    '目标 ID': ['目標 ID', 'Target ID', 'ターゲット ID', '대상 ID', 'ID destino'],
    '正在连接': ['正在連線', 'Connecting', '接続中', '연결 중', 'Conectando'],
    '截屏': ['截圖', 'Screenshot', 'スクリーンショット', '스크린샷', 'Captura'],
    '关闭远程声音（被控端静音）': ['關閉遠端聲音（被控端靜音）', 'Mute Remote Speakers', 'リモート音声をオフ（被制御側ミュート）', '원격 소리 끄기(원격 음소거)', 'Silenciar altavoz remoto'],
    '开启远程声音（取消被控端静音）': ['開啟遠端聲音（取消被控端靜音）', 'Unmute Remote Speakers', 'リモート音声をオン', '원격 소리 켜기', 'Activar altavoz remoto'],
    '关闭本地声音（主控端静音）': ['關閉本機聲音（主控端靜音）', 'Mute Local Playback', 'ローカル音声をオフ', '로컬 소리 끄기', 'Silenciar audio local'],
    '开启本地声音（取消主控端静音）': ['開啟本機聲音（取消主控端靜音）', 'Unmute Local Playback', 'ローカル音声をオン', '로컬 소리 켜기', 'Activar audio local'],
    '系统密码': ['系統密碼', 'OS Password', 'OS パスワード', 'OS 비밀번호', 'Contraseña del SO'],
    '挂断通话': ['掛斷通話', 'End Call', '通話終了', '통화 종료', 'Colgar'],
    '呼叫中...': ['呼叫中...', 'Calling...', '発信中...', '호출 중...', 'Llamando...'],
    '暂无消息，发送一条消息开始会话': ['暫無訊息，發送一條訊息開始會話', 'No messages yet. Send one to start chatting.', 'メッセージはありません。送信して会話を開始', '메시지가 없습니다. 대화를 시작해 보세요.', 'Sin mensajes. Envía uno para empezar.'],
    '阻止对方键鼠输入': ['阻止對方鍵鼠輸入', 'Block Remote Input', 'リモート入力をブロック', '원격 입력 차단', 'Bloquear entrada remota'],
    '同步双向剪贴板': ['同步雙向剪貼簿', 'Sync Clipboard', 'クリップボード同期', '클립보드 양방향 동기화', 'Sincronizar portapapeles'],
    '已关闭会话标签': ['已關閉工作階段分頁', 'Session tab closed', 'セッションタブを閉じました', '세션 탭을 닫았습니다', 'Pestaña de sesión cerrada'],
    '已进入全屏控制（按 Esc 退出）': ['已進入全螢幕控制（按 Esc 退出）', 'Entered fullscreen (press Esc to exit)', '全画面表示に入りました（Esc で終了）', '전체 화면 전환됨 (Esc로 종료)', 'Pantalla completa activada (pulsa Esc para salir)'],
    '已退出全屏模式': ['已退出全螢幕模式', 'Exited fullscreen', '全画面表示を終了しました', '전체 화면을 종료했습니다', 'Saliste de pantalla completa'],
    '远程桌面': ['遠端桌面', 'Remote Desktop', 'リモートデスクトップ', '원격 데스크톱', 'Escritorio remoto'],
    '本机 · macOS': ['本機 · macOS', 'Local · macOS', 'ローカル · macOS', '로컬 · macOS', 'Local · macOS'],
    '已选中 {name}': ['已選中 {name}', 'Selected {name}', '{name} を選択しました', '{name} 선택됨', 'Seleccionado: {name}'],
    '已取消选中': ['已取消選中', 'Selection cleared', '選択を解除しました', '선택 해제됨', 'Selección borrada'],
    '上传选中项到远程': ['上傳選中項到遠端', 'Upload selected to remote', '選択項目をリモートへアップロード', '선택 항목 원격 업로드', 'Subir selección al remoto'],
    '下载选中项到本机': ['下載選中項到本機', 'Download selected to local', '選択項目をローカルへダウンロード', '선택 항목 로컬 다운로드', 'Descargar selección a local'],
    '远程 · Win11 渲染节点': ['遠端 · Win11 算繪節點', 'Remote · Win11 Render Node', 'リモート · Win11 レンダーノード', '원격 · Win11 렌더 노드', 'Remoto · Nodo Win11'],
    '传输队列（当前空闲）': ['傳輸佇列（目前空閒）', 'Transfer Queue (Idle)', '転送キュー（待機中）', '전송 대기열 (유휴)', 'Cola de transferencias (inactiva)'],
    '传输队列（{count} 项进行中）': ['傳輸佇列（{count} 項進行中）', 'Transfer Queue ({count} active)', '転送キュー（{count} 件進行中）', '전송 대기열 ({count}개 진행 중)', 'Cola de transferencias ({count} activas)'],
    '继续': ['繼續', 'Resume', '再開', '재개', 'Reanudar'],
    '暂停': ['暫停', 'Pause', '一時停止', '일시 중지', 'Pausar'],
    '已暂停传输': ['已暫停傳輸', 'Transfer paused', '転送を一時停止しました', '전송 일시 중지됨', 'Transferencia pausada'],
    '已恢复传输': ['已恢復傳輸', 'Transfer resumed', '転送を再開しました', '전송 재개됨', 'Transferencia reanudada'],
    '已取消传输任务': ['已取消傳輸任務', 'Transfer cancelled', '転送をキャンセルしました', '전송 작업 취소됨', 'Transferencia cancelada'],
    '新建文件夹': ['新建資料夾', 'New Folder', '新規フォルダ', '새 폴더', 'Nueva carpeta'],
    '名称': ['名稱', 'Name', '名前', '이름', 'Nombre'],
    '大小': ['大小', 'Size', 'サイズ', '크기', 'Tamaño'],
    '修改时间': ['修改時間', 'Modified', '更新日時', '수정 날짜', 'Modificado'],
    '已选 {sel} 项 · 共 {total} 项': ['已選 {sel} 項 · 共 {total} 項', '{sel} selected · {total} items', '{sel} 件選択 · 全 {total} 件', '{sel}개 선택 · 총 {total}개', '{sel} sel. · {total} elementos'],
    '远程终端 · Ubuntu 生产网关': ['遠端終端機 · Ubuntu 生產閘道', 'Remote Terminal · Ubuntu Gateway', 'リモートターミナル · Ubuntu ゲートウェイ', '원격 터미널 · Ubuntu 게이트웨이', 'Terminal remoto · Puerta Ubuntu'],
    '● 已连接 · 26ms': ['● 已連線 · 26ms', '● Connected · 26ms', '● 接続済み · 26ms', '● 연결됨 · 26ms', '● Conectado · 26ms'],
    '目标 ID：891 440 219 · 无需开启 SSH，直接通过端到端加密通道交互 Shell': [
      '目標 ID：891 440 219 · 無需開啟 SSH，直接透過端到端加密通道互動 Shell',
      'Target ID: 891 440 219 · Interactive E2E encrypted shell without SSH',
      '接続先 ID：891 440 219 · SSH 不要、E2E 暗号化チャネルで直接シェル操作',
      '대상 ID: 891 440 219 · SSH 없이 E2E 암호화 채널로 직접 셸 제어',
      'ID destino: 891 440 219 · Shell interactiva cifrada E2E sin SSH',
    ],
    '已切换终端标签：{tab}': ['已切換終端機分頁：{tab}', 'Switched terminal tab: {tab}', 'ターミナルタブを切替：{tab}', '터미널 탭 전환: {tab}', 'Pestaña cambiada: {tab}'],
    '清屏': ['清屏', 'Clear', 'クリア', '화면 지우기', 'Limpiar'],
    '快捷指令': ['快捷指令', 'Quick Commands', 'クイックコマンド', '빠른 명령어', 'Comandos rápidos'],
    'hbbs 状态': ['hbbs 狀態', 'hbbs Status', 'hbbs 状態', 'hbbs 상태', 'Estado hbbs'],
    '输入命令并回车（uptime / df -h / free -h / ls / clear）...': [
      '輸入指令並按 Enter（uptime / df -h / free -h / ls / clear）...',
      'Type a command and press Enter (uptime / df -h / free -h / ls / clear)...',
      'コマンドを入力して Enter（uptime / df -h / free -h / ls / clear）...',
      '명령어를 입력하고 Enter를 누르세요 (uptime / df -h / free -h / ls / clear)...',
      'Escribe un comando y pulsa Intro (uptime / df -h / free -h / ls / clear)...',
    ],

    // Stream Quality Panel
    '场景预设 (自动匹配帧率模式与码率)': [
      '場景預設 (自動匹配幀率模式與碼率)',
      'Scene Preset (Auto-matches FPS mode & bitrate)',
      'シーンプリセット（FPSモードとビットレートを自動設定）',
      '장면 프리셋 (FPS 모드 및 비트레이트 자동 맞춤)',
      'Preajuste de escena (ajusta FPS y bitrate)',
    ],
    '画面静止时自动降帧省流量，动态操作最高至帧率上限': [
      '畫面靜止時自動降幀省流量，動態操作最高至幀率上限',
      'Drops FPS when static to save bandwidth; ramps up to FPS cap during motion',
      '静止時は自動でフレームレートを下げて省帯域、操作時は上限まで引き上げます',
      '화면이 정지되면 프레임을 낮춰 대역폭을 절약하고 움직임 시 상한까지 올립니다',
      'Reduce FPS en reposo para ahorrar ancho de banda; sube al límite en movimiento',
    ],
    '恒定帧率持续推送，适合游戏与高帧率流畅操作': [
      '恆定幀率持續推送，適合遊戲與高幀率流暢操作',
      'Steady constant frame pacing for gaming and ultra-smooth motion',
      '一定フレームレートで連続送信し、ゲームや高フレーム操作に最適です',
      '일정한 프레임 속도를 유지하여 게임 및 고주사율 조작에 적합합니다',
      'Tasa de fotogramas constante, ideal para juegos y movimiento fluido',
    ],
    '视图比例': ['檢視比例', 'View Scale', '表示スケール', '화면 비율', 'Escala de vista'],
    '自适应': ['自適應', 'Adaptive', '自動調整', '자동 맞춤', 'Adaptativo'],
    '原始 1:1': ['原始 1:1', 'Original 1:1', '原寸 1:1', '원본 1:1', 'Original 1:1'],
    '滚动视图': ['捲動檢視', 'Scroll View', 'スクロール表示', '스크롤 보기', 'Vista con desplazamiento'],
    '显示远程鼠标光标': ['顯示遠端滑鼠游標', 'Show Remote Cursor', 'リモートカーソルを表示', '원격 마우스 커서 표시', 'Mostrar cursor remoto'],
    '自适应远程分辨率': ['自適應遠端解析度', 'Adaptive Remote Resolution', 'リモート解像度を自動調整', '원격 해상도 자동 맞춤', 'Resolución remota adaptativa'],

    // Telemetry Panel
    '串流遥测': ['串流遙測', 'Stream Telemetry', 'ストリーム計測', '스트림 텔레메트리', 'Telemetría'],
    '实时帧率': ['即時幀率', 'Live FPS', '現在FPS', '실시간 FPS', 'FPS actuales'],
    '网络延迟': ['網路延遲', 'Latency', '遅延', '지연 시간', 'Latencia'],
    '实时速率': ['即時速率', 'Live Speed', '転送速度', '실시간 속도', 'Velocidad'],
    '目标码率': ['目標碼率', 'Target Bitrate', '目標ビットレート', '목표 비트레이트', 'Bitrate objetivo'],
    '帧率 / 上限': ['幀率 / 上限', 'FPS / Cap', 'FPS / 上限', 'FPS / 상한', 'FPS / Límite'],
    '视频编码 / 色度': ['視訊編碼 / 色度', 'Codec / Chroma', 'コーデック / 色度', '코덱 / 크로마', 'Códec / Croma'],
    '分辨率 / 码率上限': ['解析度 / 碼率上限', 'Resolution / Cap', '解像度 / 帯域上限', '해상도 / 비트레이트 상한', 'Resolución / Límite'],

    // Display Panel
    '远程显示器': ['遠端顯示器', 'Remote Displays', 'リモートディスプレイ', '원격 디스플레이', 'Pantallas remotas'],
    '块物理屏': ['塊實體螢幕', 'physical', '台の物理モニター', '개의 물리 모니터', 'físicas'],
    '显示器 1 (主)': ['顯示器 1 (主)', 'Display 1 (Primary)', 'ディスプレイ 1 (メイン)', '디스플레이 1 (주)', 'Pantalla 1 (Principal)'],
    '远程分辨率': ['遠端解析度', 'Remote Resolution', 'リモート解像度', '원격 해상도', 'Resolución remota'],
    '原始': ['原始', 'Original', 'オリジナル', '원본', 'Original'],
    '以独立窗口打开每个显示器': ['以獨立視窗開啟每個顯示器', 'Open each display in its own window', '各ディスプレイを別ウィンドウで開く', '각 디스플레이를 별도 창으로 열기', 'Abrir cada pantalla en ventana independiente'],
    '跟随远程鼠标自动切屏': ['跟隨遠端滑鼠自動切屏', 'Follow remote cursor across displays', 'リモートカーソルに追従して自動切替', '원격 커서를 따라 자동 화면 전환', 'Seguir cursor remoto entre pantallas'],
    '静音远程音频': ['靜音遠端音訊', 'Mute remote audio', 'リモート音声をミュート', '원격 오디오 음소거', 'Silenciar audio remoto'],
  '静音被控端扬声器': ['靜音被控端揚聲器', 'Mute remote speakers', 'リモートスピーカーをミュート', '원격 스피커 음소거', 'Silenciar altavoces remotos'],
  '静音本地播放': ['靜音本地播放', 'Mute local playback', 'ローカル再生をミュート', '로컬 재생 음소거', 'Silenciar reproducción local'],
  '快捷操作': ['快捷操作', 'Quick Actions', 'クイック操作', '빠른 작업', 'Acciones rápidas'],
  '系统控制': ['系統控制', 'System Controls', 'システム制御', '시스템 제어', 'Controles del sistema'],
  '键鼠与输入': ['鍵鼠與輸入', 'Keyboard & Mouse', 'キーボードとマウス', '키보드 및 마우스', 'Teclado y ratón'],
  '语音与聊天': ['語音與聊天', 'Chat & Voice', 'チャットと通話', '채팅 및 음성', 'Chat y voz'],
  '暂无可用操作': ['暫無可用操作', 'No actions available', '利用可能な操作がありません', '사용 가능한 작업 없음', 'Sin acciones disponibles'],
    '禁用剪贴板同步': ['停用剪貼簿同步', 'Disable clipboard sync', 'クリップボード同期を無効化', '클립보드 동기화 비활성화', 'Desactivar portapapeles'],

    // Settings Stream Defaults
    '新会话默认使用 VFR（省流按需帧）或 CFR（恒定高帧），可在悬浮窗随时覆写': [
      '新工作階段預設使用 VFR（省流按需幀）或 CFR（恆定高幀），可在懸浮窗隨時覆寫',
      'Default VFR (bandwidth-saving) or CFR (constant FPS) for new sessions; override anytime in toolbar',
      '新規セッションの既定 VFR/CFR モード（ツールバーから随時変更可能）',
      '새 세션의 기본 VFR/CFR 모드 (툴바에서 언제든 변경 가능)',
      'Modo VFR/CFR predeterminado para nuevas sesiones (editable en la barra)',
    ],
    '默认帧率上限 (Default FPS cap)': [
      '預設幀率上限 (Default FPS cap)',
      'Default FPS Cap',
      'デフォルト FPS 上限',
      '기본 FPS 상한',
      'Límite de FPS predeterminado',
    ],
    '新会话默认帧率上限（需被控端与显示器刷新率支持）': [
      '新工作階段預設幀率上限（需被控端與顯示器更新率支援）',
      'Default max FPS for new sessions (subject to host & display refresh rate)',
      '新規セッションの既定最大 FPS（ホスト側リフレッシュレート依存）',
      '새 세션의 기본 최대 FPS (호스트 및 모니터 주사율 지원 필요)',
      'FPS máximos predeterminados para nuevas sesiones',
    ],
    '默认码率上限 (Default max bitrate)': [
      '預設碼率上限 (Default max bitrate)',
      'Default Max Bitrate',
      'デフォルト最大ビットレート',
      '기본 최대 비트레이트',
      'Bitrate máximo predeterminado',
    ],
    '设为「自动」由拥塞控制自适应，或手动锁定 Mbps 上限': [
      '設為「自動」由擁塞控制自適應，或手動鎖定 Mbps 上限',
      'Set to Auto for adaptive congestion control, or lock a manual Mbps cap',
      '「自動」で輻輳制御に任せるか、手動で Mbps 上限を設定',
      '「자동」으로 혼잡 제어에 맡기거나 수동으로 Mbps 상한 고정',
      'Automático para control adaptativo o fija un límite manual en Mbps',
    ],
    '链路拥塞状态': [
      '鏈路擁塞狀態',
      'Link Congestion',
      '回線輻輳状態',
      '링크 혼잡 상태',
      'Congestión del enlace',
    ],
    '正常': ['正常', 'Normal', '正常', '정상', 'Normal'],
    '轻度拥塞': ['輕度擁塞', 'Elevated', '軽度輻輳', '경미한 혼잡', 'Elevada'],
    '拥塞': ['擁塞', 'Congested', '輻輳', '혼잡', 'Congestionado'],
    '清空': ['清空', 'Clear', 'クリア', '지우기', 'Limpiar'],
    '已导出服务器配置到剪贴板': [
      '已匯出伺服器設定到剪貼簿',
      'Server config exported to clipboard',
      'サーバー設定をクリップボードにエクスポートしました',
      '서버 설정을 클립보드에 내보냈습니다',
      'Configuración exportada al portapapeles',
    ],
    '已从剪贴板导入并应用服务器配置': [
      '已從剪貼簿匯入並套用伺服器設定',
      'Server config imported from clipboard and applied',
      'クリップボードからサーバー設定をインポートして適用しました',
      '클립보드에서 서버 설정을 가져와 적용했습니다',
      'Configuración importada y aplicada desde el portapapeles',
    ],
    '剪贴板不是有效的服务器配置 JSON': [
      '剪貼簿不是有效的伺服器設定 JSON',
      'Clipboard does not contain valid server config JSON',
      'クリップボードに有効なサーバー設定 JSON がありません',
      '클립보드에 유효한 서버 설정 JSON이 없습니다',
      'El portapapeles no contiene un JSON de servidor válido',
    ],
    '服务器配置已清空并重置': [
      '伺服器設定已清空並重設',
      'Server config cleared and reset',
      'サーバー設定をクリアしてリセットしました',
      '서버 설정이 초기화되었습니다',
      'Configuración de servidor borrada y restablecida',
    ],
    '外部插件 {name} v{ver}': [
      '外部外掛 {name} v{ver}',
      'Plugin {name} v{ver}',
      'プラグイン {name} v{ver}',
      '플러그인 {name} v{ver}',
      'Plugin {name} v{ver}',
    ],
    '内置内核 {name} v{ver}': [
      '內建核心 {name} v{ver}',
      'Built-in {name} v{ver}',
      '内蔵カーネル {name} v{ver}',
      '내장 커널 {name} v{ver}',
      'Núcleo integrado {name} v{ver}',
    ],
    '丢包率 / 拥塞丢帧': [
      '丟包率 / 擁塞丟幀',
      'Packet Loss / Drops',
      'パケットロス / ドロップ',
      '패킷 손실 / 프레임 드롭',
      'Pérdida / Fotogramas perdidos',
    ],
    '仅加载可信来源的动态库（支持 SHA-256 校验）': [
      '僅載入可信來源的動態庫（支援 SHA-256 校驗）',
      'Load trusted binaries only (SHA-256 verification supported)',
      '信頼できるバイナリのみ読み込んでください（SHA-256 検証対応）',
      '신뢰할 수 있는 바이너리만 로드하세요 (SHA-256 검증 지원)',
      'Carga solo binarios confiables (verificación SHA-256 disponible)',
    ],
    'Socks5/Http(s) proxy · 留空表示直连不走代理': [
      'Socks5/Http(s) proxy · 留空表示直連不走代理',
      'SOCKS5 / HTTP(S) proxy · Leave blank for direct connection',
      'SOCKS5 / HTTP(S) プロキシ · 空欄で直接接続',
      'SOCKS5 / HTTP(S) 프록시 · 비워두면 직접 연결',
      'Proxy SOCKS5 / HTTP(S) · Déjalo vacío para conexión directa',
    ],
    '已重新生成本机 ID：{id}': [
      '已重新產生本機 ID：{id}',
      'Regenerated Device ID: {id}',
      'デバイス ID を再生成しました：{id}',
      '기기 ID가 재생성되었습니다: {id}',
      'ID de dispositivo regenerado: {id}',
    ],
    'Signal / Relay 服务器': [
      'Signal / Relay 伺服器',
      'Signal / Relay Servers',
      'Signal / Relay サーバー',
      'Signal / Relay 서버',
      'Servidores Signal / Relay',
    ],
    '信令与中继完全分离 · 仅填域名或 IP 即可自动协商端口': [
      '信令與中繼完全分離 · 僅填網域或 IP 即可自動協商連接埠',
      'Decoupled Signal & Relay · Enter bare host/IP for automatic port negotiation',
      'Signal と Relay を完全分離 · ホスト/IP のみでポート自動ネゴシエーション',
      'Signal과 Relay 완전 분리 · 호스트/IP만 입력하면 포트 자동 협상',
      'Signal y Relay desacoplados · Introduce solo host/IP para negociación automática',
    ],
    'Signal 服务器': [
      'Signal 伺服器',
      'Signal Server',
      'Signal サーバー',
      'Signal 서버',
      'Servidor Signal',
    ],
    'Signal 公钥 (Key)': [
      'Signal 公鑰 (Key)',
      'Signal Key',
      'Signal 公開鍵 (Key)',
      'Signal 공개 키 (Key)',
      'Clave Signal (Key)',
    ],
    'Relay 中继服务器': [
      'Relay 中繼伺服器',
      'Relay Server',
      'Relay サーバー',
      'Relay 서버',
      'Servidor Relay',
    ],
    'Relay 公钥 (Key)': [
      'Relay 公鑰 (Key)',
      'Relay Key',
      'Relay 公開鍵 (Key)',
      'Relay 공개 키 (Key)',
      'Clave Relay (Key)',
    ],
    'signal.example.com (可不填端口)': [
      'signal.example.com (可不填連接埠)',
      'signal.example.com (port optional)',
      'signal.example.com (ポート省略可)',
      'signal.example.com (포트 생략 가능)',
      'signal.example.com (puerto opcional)',
    ],
    '可选 · 独立中继地址 (可不填端口)': [
      '可選 · 獨立中繼位址 (可不填連接埠)',
      'Optional · Separate relay host (port optional)',
      '任意 · 独立リレーアドレス (ポート省略可)',
      '선택 · 별도 릴레이 주소 (포트 생략 가능)',
      'Opcional · Host relay independiente (puerto opcional)',
    ],
    '可选 · 留空默认沿用 Signal 公钥': [
      '可選 · 留空預設沿用 Signal 公鑰',
      'Optional · Defaults to Signal Key when blank',
      '任意 · 空欄時は Signal 公開鍵を使用',
      '선택 · 비워두면 Signal 키 사용',
      'Opcional · Usa la clave Signal si está vacío',
    ],
    '从最近移除': [
      '從最近移除',
      'Remove from Recent',
      '履歴から削除',
      '최근 목록에서 제거',
      'Quitar de recientes',
    ],
    '已从最近记录移除 {name}': [
      '已從最近記錄移除 {name}',
      'Removed {name} from Recent',
      '{name} を履歴から削除しました',
      '최근 목록에서 {name} 제거됨',
      '{name} eliminado de recientes',
    ],
  };
}

/// Concise translation helper for SolunarDesk UI strings.
String st(String zh, [Map<String, String>? args]) => SolunarI18n.tr(zh, args);
