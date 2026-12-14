# ✈ 一键脚本, 小内存专用，可更改端口，自动保活， 兼容三大系统Alpine， Debian， Ubuntu   

VPS线路检测:  
```
bash <(curl -fsSL ae86.ccwu.cc/route)
```
bbr
```
bash <(curl -fsSL ae86.ccwu.cc/bbr)
```
frp
```
bash <(curl -fsSL ae86.ccwu.cc/frp)
```
# 🚀 VPS运行以下脚本   (端口转发小鸡安装用 → 容器端口，连接用 → 访问端口)
Argo隧道  (带链路诊断) 
```
bash <(curl -fsSL ae86.ccwu.cc/argo)
```
```
bash <(curl -fsSL https://raw.githubusercontent.com/fnosnas/Argo/main/argo.sh)
```
sing-box-Tuic (带链路诊断)  
```
bash <(curl -fsSL ae86.ccwu.cc/boxTuic)
```
HY2  (带链路诊断 端口跳跃和 Salamander 混淆
```
bash <(curl -fsSL ae86.ccwu.cc/hy2)
```
tuic 
```
bash <(curl -fsSL ae86.ccwu.cc/Tuic)
```
```
bash <(curl -fsSL https://raw.githubusercontent.com/fnosnas/Argo/main/Tuic.sh)
```
VLESS 直连
```
bash <(curl -fsSL ae86.ccwu.cc/vless)
```
```
bash <(curl -fsSL https://raw.githubusercontent.com/fnosnas/Argo/main/vless.sh)
```
Socks5 (无认证/有认证)
```
bash <(curl -fsSL https://raw.githubusercontent.com/fnosnas/Argo/main/Socks5.sh)
```
# komari
komari+隧道反代   (先创建个隧道域名，Token，端口)
```
bash <(curl -fsSL ae86.ccwu.cc/komari-Tunnel)
```

推荐:komari+nginx反代  (DNS 把 域名 改成 A 记录指向这台 VPS，在 Cloudflare 上用灰云直连响应更快)
```
bash <(curl -fsSL ae86.ccwu.cc/komari-nginx)
```

单Komari  (IP加端口访问) 分别输入以下三条命令:
```
curl -fsSL https://raw.githubusercontent.com/komari-monitor/komari/main/install-komari.sh -o install-komari.sh
```
```
chmod +x install-komari.sh
```
```
sudo ./install-komari.sh
```
或者一键命令:
```
curl -fsSL https://raw.githubusercontent.com/komari-monitor/komari/main/install-komari.sh -o install-komari.sh && chmod +x install-komari.sh && ./install-komari.sh
```
# 系统包    
Debian / Ubuntu   
```
apt update && apt install -y bash curl wget
```
Alpine Linux
```
apk update && apk add bash curl wget
```
