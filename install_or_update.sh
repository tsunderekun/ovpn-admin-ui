#!/bin/bash

# =================================================================================
# Установщик и Обновлятор для OpenVPN Admin UI (Версия 6.1 - исправлена зависимость PAM)
#
# Скрипт является идемпотентным. Его можно безопасно запускать на чистой
# системе для установки и на существующей для обновления компонентов.
#
# Использование:
# ./install_or_update.sh          - Установка или обновление
# ./install_or_update.sh uninstall - Удаление
# =================================================================================

# --- Переменные ---
ADMIN_PORT="3000"
OVPN_PORT="1194"
OVPN_PROTO="udp"
OVPN_NETWORK="10.8.0.0"
OVPN_NETMASK="255.255.255.0"
DNS_1="8.8.8.8"
DNS_2="8.8.4.4"
APP_DIR="/opt/openvpn-admin"
EASYRSA_DIR="/etc/openvpn/easy-rsa"
OVPN_DIR="/etc/openvpn"

# --- Функции ---
print_info() {
    echo "[INFO] $1"
}

print_warning() {
    echo "[WARN] $1"
}

print_error() {
    echo "[ERROR] $1" >&2
}

# --- Функции установки и обновления ---

check_tun_device() {
    print_info "Проверка наличия TUN-устройства..."
    if [ ! -e "/dev/net/tun" ]; then
        print_error "TUN-устройство не найдено по пути /dev/net/tun."
        echo "------------------------------------------------------------------"
        echo "Это типично для LXC/OpenVZ контейнеров."
        echo "Если вы используете Proxmox, добавьте в .conf вашего контейнера:"
        echo "lxc.cgroup2.devices.allow: c 10:200 rwm"
        echo "lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file"
        echo "Затем перезагрузите контейнер."
        echo "Если вы используете другого VPS-провайдера, включите TUN/TAP в панели управления."
        echo "------------------------------------------------------------------"
        exit 1
    fi
    print_info "TUN-устройство найдено."
}

install_dependencies() {
    print_info "Обновление списка пакетов и установка зависимостей..."
    # Добавляем build-essential и libpam0g-dev для нативной сборки
    apt-get update
    apt-get install -y openvpn easy-rsa nodejs npm ufw curl build-essential libpam0g-dev || print_error "Не удалось установить базовые пакеты."
}

setup_easyrsa_and_pki() {
    print_info "Проверка и настройка Easy-RSA и PKI..."
    if [ ! -d "$EASYRSA_DIR" ]; then
        print_info "Директория Easy-RSA не найдена. Создаем..."
        make-cadir "$EASYRSA_DIR" || print_error "Не удалось создать директорию easy-rsa."
    else
        print_info "Директория Easy-RSA уже существует."
    fi
    
    cd "$EASYRSA_DIR"

    if [ ! -f "vars" ]; then
        print_info "Создание файла 'vars' для Easy-RSA..."
        cat > vars <<EOF
set_var EASYRSA_REQ_COUNTRY    "RU"
set_var EASYRSA_REQ_PROVINCE   "Moscow"
set_var EASYRSA_REQ_CITY       "Moscow"
set_var EASYRSA_REQ_ORG        "OVPN Admin"
set_var EASYRSA_REQ_EMAIL      "admin@example.com"
set_var EASYRSA_REQ_OU         "IT"
set_var EASYRSA_ALGO           "ec"
set_var EASYRSA_CURVE          "secp384r1"
EOF
    fi

    if [ ! -f "pki/ca.crt" ]; then
        print_info "Корневой сертификат (CA) не найден. Создаем..."
        ./easyrsa init-pki || print_error "Ошибка инициализации PKI."
        ./easyrsa build-ca nopass || print_error "Ошибка создания корневого сертификата."
    else
        print_info "Корневой сертификат (CA) уже существует."
    fi

    if [ ! -f "pki/dh.pem" ]; then
        print_info "Файл DH не найден. Генерируем..."
        ./easyrsa gen-dh || print_error "Ошибка генерации параметров Diffie-Hellman."
    else
        print_info "Файл DH уже существует."
    fi

    if [ ! -f "pki/issued/server.crt" ]; then
        print_info "Сертификат сервера не найден. Генерируем..."
        ./easyrsa build-server-full server nopass || print_error "Ошибка создания сертификата сервера."
    else
        print_info "Сертификат сервера уже существует."
    fi
    
    if [ ! -f "pki/crl.pem" ]; then
        print_info "CRL (список отозванных сертификатов) не найден. Генерируем..."
        ./easyrsa gen-crl || print_error "Ошибка генерации CRL."
    else
        print_info "CRL уже существует."
    fi
}

configure_openvpn_server() {
    print_info "Обновление конфигурации сервера OpenVPN..."
    cat > "$OVPN_DIR/server.conf" <<EOF
port $OVPN_PORT
proto $OVPN_PROTO
dev tun
server $OVPN_NETWORK $OVPN_NETMASK

ca $EASYRSA_DIR/pki/ca.crt
cert $EASYRSA_DIR/pki/issued/server.crt
key $EASYRSA_DIR/pki/private/server.key
dh $EASYRSA_DIR/pki/dh.pem
crl-verify $EASYRSA_DIR/pki/crl.pem

push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS $DNS_1"
push "dhcp-option DNS $DNS_2"

keepalive 10 120
cipher AES-256-GCM
auth SHA256
user nobody
group nogroup
persist-key
persist-tun
status /var/log/openvpn/openvpn-status.log
log-append /var/log/openvpn/openvpn.log
verb 3
explicit-exit-notify 1
duplicate-cn

# --- Аутентификация через файл (надежный метод) ---
verify-client-cert require
auth-user-pass-verify $OVPN_DIR/auth.sh via-file
EOF

    print_info "Обновление скрипта аутентификации для работы с файлом..."
    cat > "$OVPN_DIR/auth.sh" <<'EOF'
#!/bin/bash
PASS_FILE="/etc/openvpn/users.txt"
CRED_FILE=$1

# Читаем логин и пароль из временного файла, который передал OpenVPN
USERNAME=$(head -n 1 "$CRED_FILE")
PASSWORD=$(tail -n 1 "$CRED_FILE")

# Используем grep -Fq для точного и быстрого сравнения строк
if grep -Fq "${USERNAME}:${PASSWORD}" "$PASS_FILE"; then
    exit 0
else
    # Для отладки: запишем в лог, какой пользователь не прошел проверку
    echo "$(date): Auth failed for user: '${USERNAME}'" >> /var/log/openvpn/auth-fails.log
    exit 1
fi
EOF
    chmod +x "$OVPN_DIR/auth.sh"

    # Создаем файлы, если их нет
    touch "$OVPN_DIR/users.txt"
    touch "$OVPN_DIR/expirations.txt"
    touch "$OVPN_DIR/auth-fails.log"
    mkdir -p /var/log/openvpn
    touch /var/log/openvpn/openvpn.log
    touch /var/log/openvpn/openvpn-status.log
}

setup_web_app() {
    print_info "Настройка и обновление веб-приложения..."
    mkdir -p "$APP_DIR"
    cd "$APP_DIR"

    print_info "Обновление package.json (исправлена зависимость PAM)..."
    cat > package.json <<'EOF'
{
  "name": "openvpn-admin",
  "version": "6.1.0",
  "description": "OpenVPN user management",
  "main": "server.js",
  "scripts": { "start": "node server.js" },
  "dependencies": {
    "express": "^4.17.1",
    "body-parser": "^1.19.0",
    "express-session": "^1.17.2",
    "cookie-parser": "^1.4.5",
    "authenticate-pam": "^1.0.2"
  }
}
EOF

    print_info "Обновление server.js (исправлена зависимость PAM)..."
    cat > server.js << 'EOF' 
const express = require('express');
const bodyParser = require('body-parser');
const { exec } = require('child_process');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const session = require('express-session');
const cookieParser = require('cookie-parser');
const pam = require('authenticate-pam');

const app = express();
const port = 3000;

app.use(bodyParser.urlencoded({ extended: true }));
app.use(bodyParser.json());
app.use(cookieParser());

// Настройка сессии
app.use(session({
    secret: crypto.randomBytes(32).toString('hex'),
    resave: false,
    saveUninitialized: true,
    cookie: { secure: false, maxAge: 8 * 60 * 60 * 1000 } // 8 часов
}));

const EASYRSA_PATH = '/etc/openvpn/easy-rsa';
const USERS_FILE = '/etc/openvpn/users.txt';
const EXPIRATIONS_FILE = '/etc/openvpn/expirations.txt';
const CLIENT_TEMPLATE_PATH = '/opt/openvpn-admin/client.template';

// Middleware для проверки авторизации
const isAuthenticated = (req, res, next) => {
    if (req.session.isAuthenticated) {
        return next();
    }
    res.redirect('/login');
};

// --- Роуты Авторизации ---
app.get('/login', (req, res) => {
    res.sendFile(path.join(__dirname, 'login.html'));
});

app.post('/login', (req, res) => {
    const { username, password } = req.body;
    if (!username || !password) {
        return res.status(400).send('Логин и пароль не могут быть пустыми.');
    }

    pam.authenticate(username, password, (err) => {
        if (err) {
            console.log(`PAM auth failed for ${username}: ${err}`);
            return res.status(401).send('Неверный логин или пароль.');
        }

        // Проверка на группу sudo
        exec(`groups ${username}`, (execErr, stdout, stderr) => {
            if (execErr) {
                console.error(`Could not check groups for ${username}: ${execErr}`);
                return res.status(500).send('Не удалось проверить группы пользователя.');
            }
            if (stdout.includes('sudo')) {
                req.session.isAuthenticated = true;
                req.session.username = username;
                res.redirect('/');
            } else {
                console.log(`User ${username} is not in sudo group.`);
                res.status(403).send('Доступ запрещен: пользователь не в группе sudo.');
            }
        });
    });
});

app.get('/logout', (req, res) => {
    req.session.destroy((err) => {
        res.redirect('/login');
    });
});


// --- Основные Роуты Приложения (защищенные) ---
app.get('/', isAuthenticated, (req, res) => {
    res.sendFile(path.join(__dirname, 'index.html'));
});

app.post('/generate', isAuthenticated, (req, res) => {
    console.log("Получен запрос на генерацию...");
    const { userType, username: reqUser, password: reqPass, days, hours, minutes } = req.body;

    const isTemporary = userType === 'temporary';
    const username = isTemporary ? `temp_${crypto.randomBytes(4).toString('hex')}` : reqUser;
    const password = isTemporary ? crypto.randomBytes(8).toString('hex') : reqPass;

    if (!username || (!isTemporary && !password)) {
        return res.status(400).send({ message: 'Имя пользователя и пароль обязательны для постоянных пользователей.' });
    }
    
    let totalMinutes = 0;
    if (isTemporary) {
        const d = parseInt(days) || 0;
        const h = parseInt(hours) || 0;
        const m = parseInt(minutes) || 0;
        totalMinutes = d * 24 * 60 + h * 60 + m;
        if (totalMinutes <= 0) {
            return res.status(400).send({ message: 'Для временного пользователя необходимо указать срок действия.' });
        }
    }

    const clientName = `${username.replace(/[^a-zA-Z0-9]/g, '_')}_${Date.now()}`;
    const pkiPath = `${EASYRSA_PATH}/pki`;
    const clientKeyPath = `${pkiPath}/private/${clientName}.key`;
    const clientCsrPath = `${pkiPath}/reqs/${clientName}.req`;
    const clientCrtPath = `${pkiPath}/issued/${clientName}.crt`;
    const subj = `/CN=${clientName}`;

    const csrCommand = `cd ${EASYRSA_PATH} && openssl genrsa -out ${clientKeyPath} 2048 && openssl req -new -key ${clientKeyPath} -out ${clientCsrPath} -subj "${subj}"`;
    
    exec(csrCommand, (error, stdout, stderr) => {
        if (error) {
            console.error(`Ошибка CSR: ${stderr}`);
            return res.status(500).send({ message: `Ошибка при генерации запроса сертификата: ${stderr}` });
        }
        console.log("CSR создан.");

        const signCommand = `cd ${EASYRSA_PATH} && ./easyrsa --batch sign-req client ${clientName}`;
        
        exec(signCommand, (signError, signStdout, signStderr) => {
            if (signError) {
                console.error(`Ошибка подписи: ${signStderr}`);
                return res.status(500).send({ message: `Ошибка при подписи сертификата: ${signStderr}` });
            }
            console.log("Сертификат подписан.");

            try {
                fs.appendFileSync(USERS_FILE, `${username}:${password}\n`);
                console.log(`Пользователь ${username} добавлен.`);

                if (isTemporary) {
                    const expirationTimestamp = Date.now() + totalMinutes * 60 * 1000;
                    fs.appendFileSync(EXPIRATIONS_FILE, `${expirationTimestamp} ${clientName}\n`);
                    console.log(`Записано время отзыва для ${clientName}: ${new Date(expirationTimestamp)}`);
                }

                const ca = fs.readFileSync(`${pkiPath}/ca.crt`, 'utf8');
                const cert = fs.readFileSync(clientCrtPath, 'utf8');
                const key = fs.readFileSync(clientKeyPath, 'utf8');
                const template = fs.readFileSync(CLIENT_TEMPLATE_PATH, 'utf8');

                const clientConfig = template.replace(/__CA__/g, ca).replace(/__CERT__/g, cert).replace(/__KEY__/g, key);

                res.json({
                    ovpnContent: Buffer.from(clientConfig).toString('base64'),
                    username: username,
                    password: isTemporary ? password : null,
                    fileName: `${username}.ovpn`
                });
                console.log("Данные успешно отправлены клиенту.");

            } catch (fileError) {
                console.error(`Файловая ошибка: ${fileError.message}`);
                res.status(500).send({ message: `Файловая ошибка: ${fileError.message}` });
            }
        });
    });
});

app.listen(port, '0.0.0.0', () => {
    console.log(`OpenVPN Admin UI запущен на порту ${port}`);
});
EOF

    print_info "Создание страницы входа login.html..."
    cat > login.html << 'EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Вход - OpenVPN Admin</title>
    <link href="https://cdn.jsdelivr.net/npm/bootstrap@5.1.3/dist/css/bootstrap.min.css" rel="stylesheet">
    <style>
        body { background-color: #f8f9fa; display: flex; align-items: center; justify-content: center; height: 100vh; }
        .login-container { max-width: 400px; width: 100%; }
    </style>
</head>
<body>
    <div class="login-container">
        <div class="card">
            <div class="card-header"><h3 class="text-center">Авторизация</h3></div>
            <div class="card-body">
                <div id="error-alert" class="alert alert-danger" style="display: none;"></div>
                <form id="loginForm">
                    <div class="mb-3">
                        <label for="username" class="form-label">Имя пользователя</label>
                        <input type="text" id="username" name="username" class="form-control" required>
                    </div>
                    <div class="mb-3">
                        <label for="password" class="form-label">Пароль</label>
                        <input type="password" id="password" name="password" class="form-control" required>
                    </div>
                    <div class="d-grid">
                        <button type="submit" class="btn btn-primary">Войти</button>
                    </div>
                </form>
            </div>
        </div>
    </div>
    <script>
        document.getElementById('loginForm').addEventListener('submit', async (e) => {
            e.preventDefault();
            const form = e.target;
            const username = form.username.value;
            const password = form.password.value;
            const errorAlert = document.getElementById('error-alert');

            try {
                const response = await fetch('/login', {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({ username, password })
                });

                if (response.ok) {
                    window.location.href = '/';
                } else {
                    const errorText = await response.text();
                    errorAlert.textContent = errorText || 'Ошибка авторизации';
                    errorAlert.style.display = 'block';
                }
            } catch (error) {
                errorAlert.textContent = 'Сетевая ошибка или сервер недоступен.';
                errorAlert.style.display = 'block';
            }
        });
    </script>
</body>
</html>
EOF

    print_info "Обновление index.html (добавление кнопки Выход)..."
    cat > index.html << 'EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>OpenVPN Admin</title>
    <link href="https://cdn.jsdelivr.net/npm/bootstrap@5.1.3/dist/css/bootstrap.min.css" rel="stylesheet">
    <style> body { background-color: #f8f9fa; } .container { max-width: 600px; } .card { margin-top: 50px; } .alert { display: none; } </style>
</head>
<body>
    <div class="container">
        <div class="card">
            <div class="card-header d-flex justify-content-between align-items-center">
                <h3 class="text-center mb-0">Генератор конфигураций OpenVPN</h3>
                <a href="/logout" class="btn btn-sm btn-secondary">Выход</a>
            </div>
            <div class="card-body">
                <div id="error-alert" class="alert alert-danger" role="alert"></div>
                <div id="credentials-alert" class="alert alert-success" role="alert">
                    <h4>Учетные данные временного пользователя:</h4>
                    <p><strong>Логин:</strong> <span id="cred-username"></span></p>
                    <p><strong>Пароль:</strong> <span id="cred-password"></span></p>
                </div>

                <form id="userForm">
                    <div class="mb-3">
                        <label for="userType" class="form-label">Тип пользователя</label>
                        <select id="userType" name="userType" class="form-select">
                            <option value="temporary">Временный</option>
                            <option value="permanent">Постоянный</option>
                        </select>
                    </div>

                    <div id="permanentFields">
                        <div class="mb-3"><label for="username" class="form-label">Имя пользователя</label><input type="text" id="username" name="username" class="form-control"></div>
                        <div class="mb-3"><label for="password" class="form-label">Пароль</label><input type="text" id="password" name="password" class="form-control"></div>
                    </div>

                    <div id="temporaryFields">
                        <label class="form-label">Срок действия</label>
                        <div class="input-group mb-3">
                            <span class="input-group-text">Дни</span>
                            <input type="number" id="days" name="days" class="form-control" placeholder="0" min="0">
                            <span class="input-group-text">Часы</span>
                            <input type="number" id="hours" name="hours" class="form-control" placeholder="0" min="0" max="23">
                            <span class="input-group-text">Минуты</span>
                            <input type="number" id="minutes" name="minutes" class="form-control" placeholder="0" min="0" max="59">
                        </div>
                    </div>

                    <div class="d-grid"><button type="submit" class="btn btn-primary">Сгенерировать и скачать .ovpn</button></div>
                </form>
                <div id="loading" class="text-center mt-3" style="display: none;">
                    <div class="spinner-border" role="status"></div><p>Генерация файла... пожалуйста, подождите.</p>
                </div>
            </div>
        </div>
    </div>

    <script>
        const userTypeSelect = document.getElementById('userType');
        const permanentFields = document.getElementById('permanentFields');
        const temporaryFields = document.getElementById('temporaryFields');
        const form = document.getElementById('userForm');
        const loading = document.getElementById('loading');
        const errorAlert = document.getElementById('error-alert');
        const credentialsAlert = document.getElementById('credentials-alert');

        function toggleFields() {
            if (userTypeSelect.value === 'permanent') {
                permanentFields.style.display = 'block';
                temporaryFields.style.display = 'none';
            } else {
                permanentFields.style.display = 'none';
                temporaryFields.style.display = 'block';
            }
        }
        
        function downloadBase64File(base64Data, filename) {
            const linkSource = `data:application/octet-stream;base64,${base64Data}`;
            const downloadLink = document.createElement('a');
            downloadLink.href = linkSource;
            downloadLink.download = filename;
            downloadLink.click();
        }

        userTypeSelect.addEventListener('change', toggleFields);
        
        form.addEventListener('submit', async (e) => {
            e.preventDefault();
            loading.style.display = 'block';
            errorAlert.style.display = 'none';
            credentialsAlert.style.display = 'none';

            const formData = new FormData(form);
            const data = Object.fromEntries(formData.entries());

            if (data.userType === 'temporary') {
                const days = parseInt(data.days) || 0;
                const hours = parseInt(data.hours) || 0;
                const minutes = parseInt(data.minutes) || 0;
                if (days <= 0 && hours <= 0 && minutes <= 0) {
                    errorAlert.textContent = 'Для временного пользователя необходимо указать срок действия (дни, часы или минуты).';
                    errorAlert.style.display = 'block';
                    loading.style.display = 'none';
                    return;
                }
            }

            try {
                const response = await fetch('/generate', {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify(data)
                });

                if (!response.ok) {
                    if (response.status === 401) { window.location.href = '/login'; return; }
                    const errorData = await response.json().catch(() => ({ message: response.statusText }));
                    throw new Error(errorData.message);
                }

                const result = await response.json();
                downloadBase64File(result.ovpnContent, result.fileName);

                if (result.password) {
                    document.getElementById('cred-username').textContent = result.username;
                    document.getElementById('cred-password').textContent = result.password;
                    credentialsAlert.style.display = 'block';
                }
            } catch (error) {
                errorAlert.textContent = `Не удалось сгенерировать файл: ${error.message}`;
                errorAlert.style.display = 'block';
            } finally {
                loading.style.display = 'none';
            }
        });
        toggleFields();
    </script>
</body>
</html>
EOF

    SERVER_IP=$(curl -s https://api.ipify.org || curl -s https://ifconfig.me || hostname -I | awk '{print $1}')
    print_info "Обновление client.template..."
    cat > client.template <<EOF
client
dev tun
proto $OVPN_PROTO
remote $SERVER_IP $OVPN_PORT
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
cipher AES-256-GCM
auth SHA256
verb 3
auth-user-pass

<ca>
__CA__
</ca>
<cert>
__CERT__
</cert>
<key>
__KEY__
</key>
EOF

    print_info "Установка npm зависимостей (может занять время из-за компиляции)..."
    npm install || print_error "Ошибка при установке npm пакетов. Убедитесь, что build-essential и libpam0g-dev установлены."
}

setup_auto_revoke() {
    print_info "Настройка автоматического отзыва сертификатов..."
    
    print_info "Создание скрипта отзыва (с перезапуском OpenVPN)..."
    cat > "$APP_DIR/revoke_expired.sh" <<'EOF'
#!/bin/bash
EASYRSA_DIR="/etc/openvpn/easy-rsa"
EXPIRATIONS_FILE="/etc/openvpn/expirations.txt"
LOCK_FILE="/tmp/revoke_expired.lock"

# Простая блокировка для предотвращения одновременного запуска
if [ -e "$LOCK_FILE" ]; then
    echo "Скрипт отзыва уже запущен."
    exit 1
fi
touch "$LOCK_FILE"

cd "$EASYRSA_DIR" || exit 1

CURRENT_TIME=$(date +%s)000 # Текущее время в миллисекундах
REVOKED_COUNT=0
UPDATED_EXPIRATIONS=""

if [ ! -f "$EXPIRATIONS_FILE" ]; then
    touch "$EXPIRATIONS_FILE"
fi

while read -r line; do
    if [ -z "$line" ]; then continue; fi
    EXPIRATION_TIME=$(echo "$line" | awk '{print $1}')
    CLIENT_NAME=$(echo "$line" | awk '{print $2}')
    
    if [ "$CURRENT_TIME" -gt "$EXPIRATION_TIME" ]; then
        echo "Отзыв сертификата для $CLIENT_NAME..."
        ./easyrsa --batch revoke "$CLIENT_NAME"
        REVOKED_COUNT=$((REVOKED_COUNT + 1))
    else
        UPDATED_EXPIRATIONS="${UPDATED_EXPIRATIONS}${line}\n"
    fi
done < "$EXPIRATIONS_FILE"

# Если были отозваны сертификаты, генерируем новый CRL и перезапускаем OpenVPN
if [ "$REVOKED_COUNT" -gt 0 ]; then
    echo "Генерация нового CRL..."
    ./easyrsa gen-crl
    
    echo "Перезапись файла с активными пользователями..."
    echo -e "$UPDATED_EXPIRATIONS" | sed '/^$/d' > "$EXPIRATIONS_FILE"
    
    # --- КЛЮЧЕВОЕ ИСПРАВЛЕНИЕ ---
    # Перезапускаем OpenVPN, чтобы он перечитал CRL
    echo "Перезапуск OpenVPN для применения нового CRL..."
    systemctl restart openvpn@server.service
fi

rm "$LOCK_FILE"
exit 0
EOF
    chmod +x "$APP_DIR/revoke_expired.sh"

    print_info "Настройка cron задачи..."
    cat > /etc/cron.d/openvpn-revoke <<EOF
# Запускать скрипт отзыва просроченных сертификатов OpenVPN каждую минуту
* * * * * root $APP_DIR/revoke_expired.sh >> /var/log/openvpn/revoke.log 2>&1
EOF
    touch /var/log/openvpn/revoke.log
}

configure_firewall_and_network() {
    print_info "Настройка сети и файрвола..."
    
    if ! grep -q "net.ipv4.ip_forward=1" /etc/sysctl.d/99-openvpn.conf 2>/dev/null;
 then
        echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-openvpn.conf
        sysctl -p /etc/sysctl.d/99-openvpn.conf
    fi

    IFACE=$(ip -4 route ls | grep default | grep -Po '(?<=dev )(\S+)' | head -1)
    if [ -z "$IFACE" ]; then
        print_warning "Не удалось определить основной сетевой интерфейс. NAT не настроен."
        return
    fi
    
    ufw allow $OVPN_PORT/$OVPN_PROTO >/dev/null
    ufw allow $ADMIN_PORT/tcp >/dev/null
    ufw allow OpenSSH >/dev/null

    if ! grep -q "MASQUERADE" /etc/ufw/before.rules;
 then
        sed -i "1i# START OPENVPN RULES\n*nat\n:POSTROUTING ACCEPT [0:0]\n-A POSTROUTING -s $OVPN_NETWORK/$OVPN_NETMASK -o $IFACE -j MASQUERADE\nCOMMIT\n# END OPENVPN RULES\n" /etc/ufw/before.rules
        sed -i 's/DEFAULT_FORWARD_POLICY="DROP"/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw
    fi

    if ! ufw status | grep -q "Status: active"; then
        echo "y" | ufw enable
    fi
}

setup_services() {
    print_info "Настройка и запуск системных служб..."

    cat > /etc/systemd/system/openvpn-admin.service <<EOF
[Unit]
Description=OpenVPN Admin Web UI
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=$APP_DIR
ExecStart=/usr/bin/node server.js
Restart=always

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable openvpn-admin.service
    systemctl restart openvpn-admin.service
    
    if ! systemctl is-active --quiet openvpn@server.service;
 then
        systemctl enable openvpn@server.service
        systemctl start openvpn@server.service
    else
        systemctl restart openvpn@server.service
    fi
}

uninstall_all() {
    print_warning "ВНИМАНИЕ: Эта операция удалит все компоненты OpenVPN Admin UI."
    read -p "Вы уверены, что хотите продолжить? [y/N] " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        print_info "Удаление отменено."
        exit 0
    fi

    print_info "Остановка и отключение сервисов..."
    systemctl stop openvpn-admin.service 2>/dev/null
    systemctl disable openvpn-admin.service 2>/dev/null
    systemctl stop openvpn@server.service 2>/dev/null
    systemctl disable openvpn@server.service 2>/dev/null

    print_info "Удаление файлов сервисов и cron задачи..."
    rm -f /etc/systemd/system/openvpn-admin.service
    rm -f /etc/cron.d/openvpn-revoke
    systemctl daemon-reload

    print_info "Удаление правил файрвола..."
    ufw delete allow $OVPN_PORT/$OVPN_PROTO >/dev/null
    ufw delete allow $ADMIN_PORT/tcp >/dev/null

    print_info "Удаление директории приложения..."
    rm -rf "$APP_DIR"

    print_info "Удаление конфигурационных файлов OpenVPN..."
    rm -f "$OVPN_DIR/server.conf"
    rm -f "$OVPN_DIR/auth.sh"
    rm -f "$OVPN_DIR/users.txt"
    rm -f "$OVPN_DIR/expirations.txt"
    rm -f "$OVPN_DIR/auth-fails.log"

    print_info "Удаление логов..."
    rm -rf /var/log/openvpn

    print_warning "==================== ВАЖНАЯ ИНФОРМАЦИЯ ===================="
    print_warning "Удаление завершено, но некоторые компоненты остались:"
    print_warning "1. Центр сертификации (PKI) НЕ УДАЛЕН. Он находится в: $EASYRSA_DIR"
    print_warning "   Если вы хотите его удалить, выполните: rm -rf $EASYRSA_DIR"
    print_warning "2. Пакеты (openvpn, nodejs и т.д.) НЕ УДАЛЕНЫ."
    print_warning "   Если вы хотите их удалить, выполните: apt-get purge openvpn easy-rsa nodejs npm build-essential libpam0g-dev"
    print_warning "3. Правила NAT в /etc/ufw/before.rules НЕ УДАЛЕНЫ для безопасности."
    print_warning "   Вы можете удалить их вручную, если они больше не нужны."
    print_warning "============================================================"
    print_info "Удаление завершено."
}


# --- Основной поток выполнения ---
main() {
    if [ "$1" == "uninstall" ] || [ "$1" == "--uninstall" ]; then
        uninstall_all
        exit 0
    fi

    print_info "Запуск установщика/обновлятора OpenVPN Admin (v6.1)..."
    if [ "$EUID" -ne 0 ]; then
      print_error "Пожалуйста, запустите этот скрипт от имени пользователя root."
      exit 1
    fi

    check_tun_device
    install_dependencies
    setup_easyrsa_and_pki
    configure_openvpn_server
    setup_web_app
    setup_auto_revoke
    configure_firewall_and_network
    setup_services

    SERVER_IP=$(curl -s https://api.ipify.org || curl -s https://ifconfig.me || hostname -I | awk '{print $1}')
    print_info "================================================================="
    print_info "Установка/обновление завершено!"
    print_info "Веб-интерфейс доступен по адресу: http://$SERVER_IP:$ADMIN_PORT"
    print_info "================================================================="
}

main "$@"