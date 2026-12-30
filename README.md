# settlespan_observability

[SettleSpan](https://github.com/sugowslt/SettleSpan)의 관측 서비스입니다. 실험 API에 지연과 오류를 일으켜 Prometheus가 경보를 내는 조건을 확인합니다. 부하 실험 요청은 일반 요청의 p95와 5xx 비율 계산에서 제외합니다.

결제·정산 원장의 누락을 찾는 [대사 모니터](https://github.com/sugowslt/SettleSpan/blob/main/scripts/settlement-monitor.mjs)는 상위 저장소에서 실행합니다. 이 서비스의 지연 측정값은 결제 API의 응답 시간이 아닙니다.

[경보 기준](#경보-기준) · [실행 방법](#실행-방법) · [테스트](#테스트) · [시연 화면](viewer.html)

## 요청 한 건을 추적하는 방법

```mermaid
flowchart TD
    Req["POST /api/v1/ops/events"] --> Trace["TraceIdFilter · 요청 ID"]
    Trace --> Ops["OpsEventController"]
    Ops -->|입력 오류 또는 서버 예외| Handler["GlobalExceptionHandler"]
    Handler --> Error["오류 응답 · traceId"]
    Req -->|"X-Traffic-Type"| Tags["TrafficTypeObservationConfig"]
    Tags --> Metrics["Micrometer · 요청 시간과 상태 코드"]
    Ops --> Metrics
    Handler --> Metrics
    Metrics --> Endpoint["Actuator · /actuator/prometheus"]
    P["Prometheus"] -->|수집| Endpoint
    G["Grafana"] -->|조회| P
    P -->|"일반 요청의 p95와 5xx 비율"| Rule["지연·오류 경보"]
    P -->|"수집 실패 또는 대상 부재"| Down["수집 상태 경보"]
```

`X-Trace-Id`로 실패한 요청의 응답과 로그를 연결합니다. 지표에는 개별 요청 ID 대신 [트래픽 구분 설정](app/src/main/kotlin/com/sugowslt/backendobservabilitylab/config/TrafficTypeObservationConfig.kt)이 읽은 `X-Traffic-Type`을 사용합니다.

## 경보 기준

[Prometheus 규칙](prometheus/alerts.yml)은 `POST /api/v1/ops/events`의 일반 요청만 지연과 오류율 계산에 포함합니다.

| 경보 | 조건 | 지속 시간 |
| --- | --- | --- |
| 지연 | 최근 2분의 p95가 250ms 초과 | 2분 |
| 오류 | 최근 2분의 5xx 비율이 2% 초과 | 2분 |
| 수집 불가 | 수집 실패 또는 대상 지표 부재 | 1분 |

수집 실패만으로 앱이 종료됐다고 단정할 수 없습니다. 잘못된 JSON이나 빈 요청 본문은 400으로 응답해 서버 오류율에서 제외합니다. [컨트롤러 테스트](app/src/test/kotlin/com/sugowslt/backendobservabilitylab/OpsEventControllerTest.kt)는 HTTP 상태와 지표 건수를 함께 확인합니다.

## 임계값을 넘은 시점과 실제 경보의 차이

[반복 실험 3회](week4-drill-series-result.json)에서 지표가 처음 임계값을 넘기까지 걸린 시간의 중앙값은 지연 10초, 오류 15.02초였습니다. 경보가 울리기까지 필요한 2분은 이 측정값에 포함하지 않습니다.

[일반 요청 실험](normal-traffic-false-positive-report.md)에서는 180초 동안 30번 확인했을 때 지연·오류율 경보가 없었습니다. 다른 부하 조건의 오탐 여부는 확인하지 않았습니다.

## 기술 스택

- Kotlin + Spring Boot
- Spring Actuator, Micrometer
- Prometheus, Grafana
- Docker Compose
- GitHub Actions(CI)

## 실행 방법

### 앱 실행

```bash
cd app
./gradlew bootRun
```

- Health: `http://localhost:8080/actuator/health`
- Metrics: `http://localhost:8080/actuator/prometheus`

### 관측 스택 실행

별도 터미널에서 저장소 루트로 이동합니다.

```bash
docker compose up -d
```

- Prometheus: `http://localhost:19090`
- Grafana: `http://localhost:13000` (`admin/admin`)

Grafana에는 Prometheus 데이터소스와 `SettleSpan Observability` 대시보드가 자동으로 등록됩니다.

## 테스트

저장소 루트에서 실행합니다.

```bash
cd app
./gradlew test
```

아래 명령은 저장소 루트에서 실행합니다. 앱에 부하를 주거나 실행 중인 경보 설정을 바꾸지 않습니다.

```powershell
pwsh -File scripts/test-drill-observations.ps1
pwsh -File scripts/test-drill-worker-lifecycle.ps1
cd prometheus
promtool test rules alerts.test.yml
```

### 반복 실험의 판정 기준

Prometheus가 최근 45초 이내에 앱 지표를 수집했고 이전 실험의 지연·오류율이 기준을 넘지 않을 때만 시작합니다. 기준선을 확인하지 못한 회차는 건너뜁니다.

| 기록값 | 의미 |
| --- | --- |
| `-1` | 정해진 시간 안에 지표가 임계값을 넘지 않았습니다. |
| `null` | 지표 조회가 실패했거나 부하 워커가 제한 시간 안에 끝나지 않았습니다. |

두 값은 중앙값에서 제외합니다. 지표별로 유효한 측정값이 3건 미만이면 중앙값을 `null`로 남깁니다. 한 회차라도 끝나지 않으면 `complete: false`를 기록하고 실패로 종료합니다.

## 실험을 반복할 때 생긴 문제

이전 실험의 부하가 최근 2분의 집계에 남아 있으면 다음 회차를 시작하자마자 임계값을 넘은 것처럼 보입니다. 그래서 매회 부하를 중단하고 기준선이 회복될 때까지 기다립니다.

지표가 보이지 않을 때는 Prometheus 설정의 마운트 경로와 HTTP 요청 히스토그램을 확인합니다. 지연 p95 계산에는 히스토그램 버킷이 필요합니다. [경보 규칙 테스트](prometheus/alerts.test.yml)에서 수집 상태와 임계값 조건을 확인할 수 있습니다.
