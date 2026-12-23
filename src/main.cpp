#include <Arduino.h>
#include <SPI.h>
#include <WiFi.h>
#include <esp_wifi.h>
#include <HTTPClient.h>
#include <Adafruit_GFX.h>
#include <Adafruit_ILI9341.h>
#include <TinyGPSPlus.h>
#include "secrets.h"

// ESP32 擴展板，D 編號就是 GPIO 編號
// 2.8" SPI TFT 240x320
//   VCC -> 3.3V    GND -> GND    LED -> 3.3V
//   CS -> D5       RESET -> D27  DC -> D21
//   SDI/MOSI -> D23   SCK -> D14   SDO/MISO -> D19
// 光照 AO -> D34
// DHT11 DATA -> D33。不要接 D12：開機時 D12 被拉高會讓 ESP32 把 Flash 當成 1.8V 而不斷重開。
// 紅綠燈：R -> D4，Y -> D2，G -> D15
// TVOC：模組 TX -> D18，模組 RX -> D17，9600
// PMS5003：模組 TX -> D25，模組 RX -> D26，9600，VCC=5V
// 北斗：模組 TX -> D16，模組 RX -> D32，9600

static const int TFT_SCLK = 14;
static const int TFT_MISO = 19;
static const int TFT_MOSI = 23;
static const int TFT_CS = 5;
static const int TFT_DC = 21;
static const int TFT_RST = 27;

static const int LIGHT_PIN = 34;
static const int DHT_PIN = 33;
static const int PIN_R = 4;
static const int PIN_Y = 2;
static const int PIN_G = 15;

static const int LAMP_G = 0;
static const int LAMP_Y = 1;
static const int LAMP_R = 2;

static const int TVOC_RX = 18;
static const int TVOC_TX = 17;
static const int PMS_RX = 25;
static const int PMS_TX = 26;
static const int GNSS_RX = 16;
static const int GNSS_TX = 32;

static const uint16_t TVOC_LIMIT = 600;
static const uint16_t CH2O_LIMIT = 100;
static const uint16_t CO2_LIMIT = 1000;
static const uint16_t PM25_LIMIT = 35;

Adafruit_ILI9341 tft(TFT_CS, TFT_DC, TFT_RST);
TinyGPSPlus gps;
WiFiServer dashServer(80);
bool dashStarted = false;
int shownLight = 0;
int dhtTemp = 0;
int dhtHum = 0;
bool dhtOk = false;
static portMUX_TYPE dhtMux = portMUX_INITIALIZER_UNLOCKED;

uint16_t tvocUg = 0;
uint16_t ch2oUg = 0;
uint16_t co2Ppm = 0;
bool airValid = false;

uint16_t pm1 = 0;
uint16_t pm25 = 0;
uint16_t pm10 = 0;
bool pmValid = false;
uint32_t pmsBytes = 0;
uint32_t gnssBytes = 0;
uint32_t gnssDollars = 0;
uint32_t gnssBaud = 9600;
char gnssSample[40];
uint8_t gnssSampleLen = 0;

uint8_t tvocFrame[9];
uint8_t tvocIndex = 0;
uint8_t pmsFrame[32];
uint8_t pmsIndex = 0;

static void pollTvoc() {
  while (Serial1.available() > 0) {
    uint8_t b = Serial1.read();

    if (tvocIndex == 0) {
      if (b == 0x2C) tvocFrame[tvocIndex++] = b;
      continue;
    }
    if (tvocIndex == 1 && b != 0xE4) {
      tvocIndex = 0;
      if (b == 0x2C) tvocFrame[tvocIndex++] = b;
      continue;
    }

    tvocFrame[tvocIndex++] = b;
    if (tvocIndex < 9) continue;

    tvocIndex = 0;
    uint8_t sum = 0;
    for (uint8_t i = 0; i < 8; i++) sum += tvocFrame[i];
    if (sum != tvocFrame[8]) continue;

    tvocUg = (uint16_t)((tvocFrame[2] << 8) | tvocFrame[3]);
    ch2oUg = (uint16_t)((tvocFrame[4] << 8) | tvocFrame[5]);
    co2Ppm = (uint16_t)((tvocFrame[6] << 8) | tvocFrame[7]);
    airValid = true;
  }
}

static void pmsSend(const uint8_t *cmd, size_t len) {
  Serial0.write(cmd, len);
}

static void wakePms() {
  static const uint8_t wake[] = {0x42, 0x4D, 0xE4, 0x00, 0x01, 0x01, 0x75};
  static const uint8_t active[] = {0x42, 0x4D, 0xE1, 0x00, 0x01, 0x01, 0x72};
  pmsSend(wake, sizeof(wake));
  delay(50);
  pmsSend(active, sizeof(active));
}

static void pollPms() {
  while (Serial0.available() > 0) {
    uint8_t b = Serial0.read();
    pmsBytes++;

    if (pmsIndex == 0) {
      if (b == 0x42) pmsFrame[pmsIndex++] = b;
      continue;
    }
    if (pmsIndex == 1 && b != 0x4D) {
      pmsIndex = 0;
      if (b == 0x42) pmsFrame[pmsIndex++] = b;
      continue;
    }

    pmsFrame[pmsIndex++] = b;
    if (pmsIndex < 32) continue;

    pmsIndex = 0;
    uint16_t sum = 0;
    for (uint8_t i = 0; i < 30; i++) sum += pmsFrame[i];
    uint16_t chk = (uint16_t)((pmsFrame[30] << 8) | pmsFrame[31]);
    if (sum != chk) continue;

    pm1 = (uint16_t)((pmsFrame[10] << 8) | pmsFrame[11]);
    pm25 = (uint16_t)((pmsFrame[12] << 8) | pmsFrame[13]);
    pm10 = (uint16_t)((pmsFrame[14] << 8) | pmsFrame[15]);
    pmValid = true;
  }
}

static void noteGnss(char c) {
  gnssBytes++;
  if (c == '$') gnssDollars++;
  if (gnssSampleLen < sizeof(gnssSample) - 1 && (c == '$' || gnssSampleLen > 0)) {
    if (c == '\r' || c == '\n') {
      if (gnssSampleLen > 8) gnssSampleLen = sizeof(gnssSample) - 1;
    } else {
      gnssSample[gnssSampleLen++] = c;
      gnssSample[gnssSampleLen] = '\0';
    }
  }
  gps.encode(c);
}

static void pollGnss() {
  while (Serial2.available() > 0) noteGnss((char)Serial2.read());
}

static void listenGnss(uint32_t ms) {
  uint32_t start = millis();
  while (millis() - start < ms) {
    pollGnss();
    delay(5);
  }
}

static void probeGnss() {
  gnssSample[0] = '\0';
  gnssSampleLen = 0;
  Serial2.begin(9600, SERIAL_8N1, GNSS_RX, GNSS_TX);
  listenGnss(1500);
  Serial.printf("GNSS 9600 bytes=%lu $=%lu [%s]\n",
                (unsigned long)gnssBytes, (unsigned long)gnssDollars, gnssSample);
  Serial.flush();
  if (gnssDollars > 0) return;

  Serial2.end();
  delay(20);
  gnssBaud = 115200;
  gnssBytes = 0;
  gnssDollars = 0;
  gnssSampleLen = 0;
  gnssSample[0] = '\0';
  Serial2.begin(115200, SERIAL_8N1, GNSS_RX, GNSS_TX);
  listenGnss(1200);
  Serial.printf("GNSS 115200 bytes=%lu $=%lu [%s]\n",
                (unsigned long)gnssBytes, (unsigned long)gnssDollars, gnssSample);
  Serial.flush();
}

static void setLamp(int lamp) {
  digitalWrite(PIN_R, lamp == LAMP_R ? HIGH : LOW);
  digitalWrite(PIN_Y, lamp == LAMP_Y ? HIGH : LOW);
  digitalWrite(PIN_G, lamp == LAMP_G ? HIGH : LOW);
}

static bool overLimit() {
  if (airValid && (tvocUg > TVOC_LIMIT || ch2oUg > CH2O_LIMIT || co2Ppm > CO2_LIMIT)) return true;
  if (pmValid && pm25 > PM25_LIMIT) return true;
  return false;
}

static bool warningZone() {
  if (airValid && (tvocUg > TVOC_LIMIT * 7 / 10 || ch2oUg > CH2O_LIMIT * 7 / 10 || co2Ppm > CO2_LIMIT * 7 / 10)) return true;
  if (pmValid && pm25 > PM25_LIMIT * 7 / 10) return true;
  return false;
}

static int chooseLamp() {
  if (overLimit()) return LAMP_R;
  if (!airValid || !pmValid || warningZone()) return LAMP_Y;
  return LAMP_G;
}

static int dhtWait(int level, uint32_t timeoutUs) {
  uint32_t start = micros();
  while (digitalRead(DHT_PIN) != level) {
    if ((micros() - start) > timeoutUs) return -1;
  }
  return (int)(micros() - start);
}

static bool readDht11(int *tempC, int *hum) {
  pinMode(DHT_PIN, OUTPUT);
  digitalWrite(DHT_PIN, LOW);
  delay(20);
  pinMode(DHT_PIN, INPUT_PULLUP);

  uint8_t data[5] = {0, 0, 0, 0, 0};
  bool ok = true;
  portENTER_CRITICAL(&dhtMux);
  if (dhtWait(LOW, 250) < 0 || dhtWait(HIGH, 250) < 0 || dhtWait(LOW, 250) < 0) {
    ok = false;
  } else {
    for (int i = 0; i < 40; i++) {
      if (dhtWait(HIGH, 120) < 0) {
        ok = false;
        break;
      }
      uint32_t highStart = micros();
      if (dhtWait(LOW, 160) < 0) {
        ok = false;
        break;
      }
      data[i / 8] <<= 1;
      if ((micros() - highStart) > 40) data[i / 8] |= 1;
    }
  }
  portEXIT_CRITICAL(&dhtMux);
  if (!ok) return false;
  if (data[4] != (uint8_t)(data[0] + data[1] + data[2] + data[3])) return false;
  if (data[0] > 100 || data[2] > 80) return false;
  *hum = data[0];
  *tempC = data[2];
  return true;
}

static void pollDht() {
  static uint32_t last = 0;
  static uint8_t misses = 0;
  uint32_t now = millis();
  if (last != 0 && now - last < 2000) return;
  last = now;
  int tempC = 0;
  int hum = 0;
  if (!readDht11(&tempC, &hum)) {
    if (misses < 5) misses++;
    if (misses >= 3) dhtOk = false;
    static uint32_t lastLog = 0;
    if (now - lastLog > 10000) {
      lastLog = now;
      Serial.println("DHT11 no data");
    }
    return;
  }
  if (!dhtOk || tempC != dhtTemp || hum != dhtHum) {
    Serial.printf("DHT11 T=%d H=%d\n", tempC, hum);
  }
  dhtTemp = tempC;
  dhtHum = hum;
  dhtOk = true;
  misses = 0;
}

static void lineAt(int16_t y, const char *text, uint16_t color) {
  tft.setTextSize(2);
  tft.setTextColor(color, ILI9341_BLACK);
  tft.setCursor(8, y);
  tft.print(text);
}

static uint16_t bandColor(uint32_t value, uint16_t warn, uint16_t limit) {
  if (value > limit) return ILI9341_RED;
  if (value > warn) return ILI9341_YELLOW;
  return ILI9341_GREEN;
}

static void paintAt(int16_t x, int16_t y, const char *text, uint16_t color) {
  tft.setTextSize(2);
  tft.setTextColor(color, ILI9341_BLACK);
  tft.setCursor(x, y);
  tft.print(text);
}

static void drawBands() {
  tft.setTextSize(1);
  tft.setCursor(8, 188);
  tft.setTextColor(ILI9341_GREEN, ILI9341_BLACK);
  tft.print("GREEN  ");
  tft.setTextColor(ILI9341_WHITE, ILI9341_BLACK);
  tft.print("TVOC<=420  HCHO<=70   PM2.5<=24 ug/m3");
  tft.setCursor(8, 200);
  tft.setTextColor(ILI9341_YELLOW, ILI9341_BLACK);
  tft.print("YELLOW ");
  tft.setTextColor(ILI9341_WHITE, ILI9341_BLACK);
  tft.print("TVOC<=600  HCHO<=100  PM2.5<=35");
  tft.setCursor(8, 212);
  tft.setTextColor(ILI9341_RED, ILI9341_BLACK);
  tft.print("RED    ");
  tft.setTextColor(ILI9341_WHITE, ILI9341_BLACK);
  tft.print("TVOC>600   HCHO>100   PM2.5>35");
  tft.setCursor(8, 224);
  tft.setTextColor(ILI9341_WHITE, ILI9341_BLACK);
  tft.print("CO2 ppm  GREEN<=700  YELLOW<=1000  RED>1000");
}

static const uint8_t WIFI_ICON[] PROGMEM = {
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x7E, 0x00,
    0x03, 0xFF, 0xC0, 0x0E, 0x00, 0x70, 0x18, 0x00, 0x18, 0x30, 0x7E, 0x0C,
    0x61, 0xC3, 0x86, 0x06, 0x00, 0x60, 0x0C, 0x00, 0x30, 0x08, 0x7E, 0x10,
    0x00, 0xC3, 0x00, 0x01, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x18, 0x00, 0x00, 0x3C, 0x00, 0x00, 0x18, 0x00, 0x00, 0x00, 0x00,
};

static const int OFFLINE_W = 52;
static const int OFFLINE_H = 17;
static const uint8_t OFFLINE_LABEL[] PROGMEM = {
    0x01, 0x80, 0x18, 0x08, 0x03, 0x06, 0x00, 0x01, 0x80, 0x0D, 0xFF, 0xC3, 0x02, 0x00,
    0x7F, 0xFE, 0x05, 0xFF, 0xC3, 0x3F, 0xF0, 0x7F, 0xFE, 0x00, 0x08, 0x03, 0x3F, 0xF0,
    0x01, 0x80, 0x3E, 0xFF, 0x8F, 0x88, 0xC0, 0x01, 0x80, 0x3E, 0xC8, 0x8F, 0x8C, 0xC0,
    0x01, 0x80, 0x0C, 0xFF, 0x83, 0x7F, 0xF0, 0xFF, 0xFF, 0x0C, 0xC8, 0x83, 0x7F, 0xF0,
    0xFF, 0xFF, 0x18, 0xC8, 0x83, 0x84, 0x00, 0x03, 0xC0, 0x3E, 0xFF, 0x87, 0x84, 0x40,
    0x07, 0xE0, 0x3E, 0x08, 0x0F, 0x7F, 0xF0, 0x0D, 0xB0, 0x07, 0xFF, 0xCF, 0x7F, 0xF0,
    0x19, 0x98, 0x0D, 0xFF, 0xC3, 0x18, 0xC0, 0x31, 0x8C, 0x0C, 0x08, 0x03, 0x1F, 0x80,
    0xE1, 0x87, 0x1E, 0x00, 0x03, 0x0F, 0xC0, 0x41, 0x82, 0x3B, 0xFF, 0xCF, 0x3C, 0xF0,
    0x01, 0x80, 0x11, 0xFF, 0xC6, 0x30, 0x20,
};

static bool joinWifi(uint32_t timeoutMs) {
  WiFi.persistent(false);
  WiFi.mode(WIFI_STA);
  WiFi.setSleep(false);
  WiFi.setAutoReconnect(true);
  esp_wifi_set_protocol(WIFI_IF_STA, WIFI_PROTOCOL_11B | WIFI_PROTOCOL_11G);
  if (WiFi.status() == WL_CONNECTED) return true;
  WiFi.disconnect(false);
  delay(80);
  WiFi.begin(WIFI_SSID, WIFI_PASS);
  uint32_t start = millis();
  while (WiFi.status() != WL_CONNECTED && millis() - start < timeoutMs) delay(200);
  return WiFi.status() == WL_CONNECTED;
}

static void connectWifi() {
  tft.setTextSize(2);
  tft.setTextColor(ILI9341_WHITE);
  tft.setCursor(16, 150);
  tft.print("WiFi connecting...");
  bool ok = joinWifi(20000);
  if (!ok) ok = joinWifi(20000);
  tft.fillRect(0, 140, tft.width(), 40, ILI9341_BLACK);
  tft.setCursor(16, 150);
  if (ok) {
    tft.print("WiFi OK");
    Serial.print("WiFi ");
    Serial.println(WiFi.localIP());
  } else {
    tft.print("WiFi failed");
    Serial.println("WiFi failed");
  }
  Serial.flush();
}

static void drawNet(int lamp) {
  uint16_t header = ILI9341_DARKGREEN;
  uint16_t title = ILI9341_WHITE;
  if (lamp == LAMP_R) {
    header = ILI9341_RED;
  } else if (lamp == LAMP_Y) {
    header = ILI9341_YELLOW;
    title = ILI9341_BLACK;
  }
  bool on = WiFi.status() == WL_CONNECTED;
  static int lastOn = -1;
  static uint16_t lastHeader = 0xFFFF;
  if (lastOn != (int)on || lastHeader != header) {
    tft.fillRect(96, 4, 220, 32, header);
    lastOn = on;
    lastHeader = header;
  }
  if (on) {
    String ssid = WiFi.SSID();
    const char *src = ssid.length() ? ssid.c_str() : WIFI_SSID;
    char name[16];
    snprintf(name, sizeof(name), "%.15s", src);
    int chars = strlen(name);
    tft.setTextSize(2);
    tft.setTextColor(title, header);
    tft.setCursor(280 - chars * 12, 12);
    tft.print(name);
    tft.drawBitmap(284, 8, WIFI_ICON, 24, 24, title, header);
  } else {
    tft.drawBitmap(320 - 8 - OFFLINE_W, (40 - OFFLINE_H) / 2, OFFLINE_LABEL, OFFLINE_W, OFFLINE_H, title, header);
  }
}

static void uploadThingSpeak(int light) {
  if (WiFi.status() != WL_CONNECTED) {
    static uint32_t lastTry = 0;
    if (millis() - lastTry > 8000) {
      lastTry = millis();
      WiFi.disconnect(false);
      WiFi.begin(WIFI_SSID, WIFI_PASS);
    }
    return;
  }

  static uint32_t lastTs = 0;
  if (lastTs != 0 && millis() - lastTs < 20000) return;
  lastTs = millis();

  // This channel stores only field1-4. The integer part is the reading.
  // The fraction carries the rest: PM, flags, RSSI, satellites, temperature, humidity.
  int rssi = WiFi.RSSI();
  int rssiAbs = rssi < 0 ? -rssi : rssi;
  if (rssiAbs > 99) rssiAbs = 99;
  uint16_t pm1e = pmValid ? pm1 : 0;
  uint16_t pm25e = pmValid ? pm25 : 0;
  uint16_t pm10e = pmValid ? pm10 : 0;
  if (pm1e > 999) pm1e = 999;
  if (pm25e > 999) pm25e = 999;
  if (pm10e > 999) pm10e = 999;
  int tempEnc = dhtOk ? dhtTemp + 100 : 0;
  int humEnc = dhtOk ? dhtHum : 0;
  if (tempEnc < 0) tempEnc = 0;
  if (tempEnc > 999) tempEnc = 999;
  if (humEnc < 0) humEnc = 0;
  if (humEnc > 999) humEnc = 999;
  uint32_t sats = gps.satellites.isValid() ? gps.satellites.value() : 0;
  if (sats > 99) sats = 99;

  char url[320];
  int n = snprintf(url, sizeof(url),
                   "http://api.thingspeak.com/update?api_key=%s"
                   "&field1=%d.%03u%u%02d"
                   "&field2=%u.%03u%u"
                   "&field3=%u.%03u%02lu%u"
                   "&field4=%u.%03d%03d%u",
                   THINGSPEAK_KEY, light, pm1e, pmValid ? 1 : 0, rssiAbs,
                   tvocUg, pm25e, airValid ? 1 : 0,
                   ch2oUg, pm10e, (unsigned long)sats, gps.location.isValid() ? 1 : 0,
                   co2Ppm, tempEnc, humEnc, dhtOk ? 1 : 0);
  if (n < 0 || n >= (int)sizeof(url)) return;
  if (gps.location.isValid()) {
    int m = snprintf(url + n, sizeof(url) - n, "&lat=%.6f&long=%.6f", gps.location.lat(), gps.location.lng());
    if (m < 0 || n + m >= (int)sizeof(url)) return;
  }

  WiFiClient client;
  HTTPClient http;
  http.setConnectTimeout(2500);
  http.setTimeout(2500);
  if (http.begin(client, url)) {
    http.GET();
    http.end();
  }
}

static void handleDash() {
  if (WiFi.status() != WL_CONNECTED) return;
  if (!dashStarted) {
    dashServer.begin();
    dashStarted = true;
  }

  WiFiClient client = dashServer.available();
  if (!client) return;
  client.setTimeout(5);

  char line[48] = {0};
  int n = 0;
  uint32_t start = millis();
  while (millis() - start < 40 && n < (int)sizeof(line) - 1) {
    if (!client.available()) {
      delay(1);
      continue;
    }
    char c = client.read();
    if (c == '\n') break;
    if (c != '\r') line[n++] = c;
  }
  uint32_t drain = millis();
  while (client.available() && millis() - drain < 20) client.read();

  int lamp = chooseLamp();
  const char *lampName = lamp == LAMP_R ? "RED" : lamp == LAMP_G ? "GREEN" : "YELLOW";
  uint32_t sats = gps.satellites.isValid() ? gps.satellites.value() : 0;
  bool fix = gps.location.isValid();
  IPAddress ip = WiFi.localIP();
  char body[512];
  char climate[48];
  if (dhtOk) snprintf(climate, sizeof(climate), "\"temp\":%d,\"hum\":%d,\"dht\":1", dhtTemp, dhtHum);
  else snprintf(climate, sizeof(climate), "\"temp\":null,\"hum\":null,\"dht\":0");
  int len;
  if (fix) {
    len = snprintf(body, sizeof(body),
                   "{\"light\":%d,\"tvoc\":%u,\"hcho\":%u,\"co2\":%u,\"pm1\":%u,\"pm25\":%u,\"pm10\":%u,"
                   "\"air\":%d,\"pmok\":%d,%s,\"lamp\":\"%s\",\"sats\":%lu,\"fix\":1,\"lat\":%.6f,\"lng\":%.6f,"
                   "\"rssi\":%d,\"ip\":\"%u.%u.%u.%u\",\"ssid\":\"%s\"}",
                   shownLight, tvocUg, ch2oUg, co2Ppm, pm1, pm25, pm10,
                   airValid ? 1 : 0, pmValid ? 1 : 0, climate, lampName, (unsigned long)sats,
                   gps.location.lat(), gps.location.lng(), WiFi.RSSI(),
                   ip[0], ip[1], ip[2], ip[3], WIFI_SSID);
  } else {
    len = snprintf(body, sizeof(body),
                   "{\"light\":%d,\"tvoc\":%u,\"hcho\":%u,\"co2\":%u,\"pm1\":%u,\"pm25\":%u,\"pm10\":%u,"
                   "\"air\":%d,\"pmok\":%d,%s,\"lamp\":\"%s\",\"sats\":%lu,\"fix\":0,\"lat\":null,\"lng\":null,"
                   "\"rssi\":%d,\"ip\":\"%u.%u.%u.%u\",\"ssid\":\"%s\"}",
                   shownLight, tvocUg, ch2oUg, co2Ppm, pm1, pm25, pm10,
                   airValid ? 1 : 0, pmValid ? 1 : 0, climate, lampName, (unsigned long)sats,
                   WiFi.RSSI(), ip[0], ip[1], ip[2], ip[3], WIFI_SSID);
  }
  if (len < 0 || len >= (int)sizeof(body)) {
    client.stop();
    return;
  }

  if (strncmp(line, "OPTIONS", 7) == 0) {
    client.print("HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\n"
                 "Access-Control-Allow-Methods: GET, OPTIONS\r\n"
                 "Access-Control-Allow-Headers: *\r\nConnection: close\r\n\r\n");
  } else {
    client.printf("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                  "Access-Control-Allow-Origin: *\r\nConnection: close\r\n"
                  "Content-Length: %d\r\n\r\n%s",
                  len, body);
  }
  client.stop();
}

void setup() {
  digitalWrite(PIN_R, LOW);
  digitalWrite(PIN_Y, LOW);
  digitalWrite(PIN_G, LOW);
  pinMode(PIN_R, OUTPUT);
  pinMode(PIN_Y, OUTPUT);
  pinMode(PIN_G, OUTPUT);
  setLamp(LAMP_Y);

  Serial.begin(115200);
  delay(200);
  analogReadResolution(12);
  analogSetPinAttenuation(LIGHT_PIN, ADC_11db);

  Serial.println("TFT begin");
  SPI.begin(TFT_SCLK, TFT_MISO, TFT_MOSI, TFT_CS);
  tft.begin(16000000);
  tft.setRotation(1);
  tft.fillScreen(ILI9341_BLACK);
  tft.setTextColor(ILI9341_WHITE);
  tft.setTextSize(3);
  tft.setCursor(16, 90);
  tft.print("System Booting...");

  Serial.printf("TFT %d x %d\n", tft.width(), tft.height());
  Serial.printf("Light D34=%d\n", analogRead(LIGHT_PIN));
  connectWifi();
  setLamp(LAMP_Y);

  Serial1.begin(9600, SERIAL_8N1, TVOC_RX, TVOC_TX);
  probeGnss();
  Serial.flush();
  delay(80);
  Serial0.begin(9600, SERIAL_8N1, PMS_RX, PMS_TX);
  wakePms();
  delay(400);
}

void loop() {
  pollTvoc();
  pollPms();
  pollGnss();
  pollDht();
  handleDash();

  static uint32_t lastDraw = 0;
  if (millis() - lastDraw < 1000) return;
  lastDraw = millis();

  static uint32_t lastWake = 0;
  if (!pmValid && millis() - lastWake > 5000) {
    lastWake = millis();
    wakePms();
  }

  int light = 0;
  for (int i = 0; i < 8; i++) light += analogRead(LIGHT_PIN);
  light /= 8;
  shownLight = light;

  uploadThingSpeak(light);

  int lamp = chooseLamp();
  setLamp(lamp);

  static bool cleared = false;
  static int shownLamp = -1;
  if (!cleared) {
    tft.fillScreen(ILI9341_BLACK);
    drawBands();
    cleared = true;
    shownLamp = -1;
  }
  if (shownLamp != lamp) {
    shownLamp = lamp;
    uint16_t header = ILI9341_DARKGREEN;
    uint16_t title = ILI9341_WHITE;
    const char *lampName = "GREEN";
    if (lamp == LAMP_R) {
      header = ILI9341_RED;
      lampName = "RED";
    } else if (lamp == LAMP_Y) {
      header = ILI9341_YELLOW;
      title = ILI9341_BLACK;
      lampName = "YELLOW";
    }
    tft.fillRect(0, 0, tft.width(), 40, header);
    tft.setTextSize(2);
    tft.setTextColor(title);
    tft.setCursor(12, 12);
    tft.print(lampName);
  }
  drawNet(lamp);

  char text[32];
  char num[8];
  snprintf(text, sizeof(text), "Light %-5d            ", light);
  lineAt(44, text, ILI9341_WHITE);

  if (airValid) snprintf(text, sizeof(text), "TVOC %-4u  HCHO %-4u ", tvocUg, ch2oUg);
  else snprintf(text, sizeof(text), "TVOC --    HCHO --   ");
  lineAt(66, text, ILI9341_WHITE);
  if (airValid) {
    snprintf(num, sizeof(num), "%-4u", tvocUg);
    paintAt(8 + 5 * 12, 66, num, bandColor(tvocUg, 420, TVOC_LIMIT));
    snprintf(num, sizeof(num), "%-4u", ch2oUg);
    paintAt(8 + 16 * 12, 66, num, bandColor(ch2oUg, 70, CH2O_LIMIT));
  }

  if (airValid) snprintf(text, sizeof(text), "CO2 %-5u ppm         ", co2Ppm);
  else snprintf(text, sizeof(text), "CO2 -- ppm            ");
  lineAt(88, text, ILI9341_WHITE);
  if (airValid) {
    snprintf(num, sizeof(num), "%-5u", co2Ppm);
    paintAt(8 + 4 * 12, 88, num, bandColor(co2Ppm, 700, CO2_LIMIT));
  }

  if (pmValid) snprintf(text, sizeof(text), "PM1 %-3u PM2.5 %-3u ug/m3", pm1, pm25);
  else snprintf(text, sizeof(text), "PM1 --  PM2.5 -- ug/m3 ");
  lineAt(110, text, ILI9341_WHITE);
  if (pmValid) {
    snprintf(num, sizeof(num), "%-3u", pm25);
    paintAt(8 + 14 * 12, 110, num, bandColor(pm25, 24, PM25_LIMIT));
  }

  if (pmValid) snprintf(text, sizeof(text), "PM10 %-4u             ", pm10);
  else snprintf(text, sizeof(text), "PM10 --               ");
  lineAt(132, text, ILI9341_WHITE);

  uint32_t sats = gps.satellites.isValid() ? gps.satellites.value() : 0;
  if (gps.location.isValid()) {
    snprintf(text, sizeof(text), "%8.4f,%9.4f ", gps.location.lat(), gps.location.lng());
  } else if (gnssBytes == 0) {
    snprintf(text, sizeof(text), "GNSS no data          ");
  } else if (gnssDollars == 0) {
    snprintf(text, sizeof(text), "GNSS baud? %lu       ", (unsigned long)gnssBaud);
  } else {
    snprintf(text, sizeof(text), "GNSS sat %-2lu b%-6lu ", (unsigned long)sats, (unsigned long)gnssBytes);
  }
  lineAt(154, text, ILI9341_WHITE);

  if (dhtOk) snprintf(text, sizeof(text), "Temp %2dC  Hum %2d%%        ", dhtTemp, dhtHum);
  else snprintf(text, sizeof(text), "Temp --C  Hum --%%        ");
  lineAt(172, text, ILI9341_WHITE);
}
