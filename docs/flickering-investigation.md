# 3DGS Rendering Flickering/Shaking Investigation

## Problem

Apple Vision Pro에서 1.15M+ Gaussian splats를 렌더링할 때, 머리를 움직이면 3D 모델이 흔들리거나 잠시 사라졌다가 다시 나타나는 현상 발생.

- splat 수가 많을수록 심함 (1.15M → 눈에 띔, 1.4M → 심각)
- UI 윈도우까지 함께 흔들리는 경우도 있음
- 화면 녹화에는 흔들림이 안 잡힘 (`highQualityDepth = false` 기준)

---

## Root Cause Analysis

### Vision Pro 렌더링 파이프라인 이해

Vision Pro는 매 프레임 다음 과정을 거친다:

```
앱 렌더링 (GPU)  →  Compositor  →  Reprojection  →  디스플레이
   ↓                                    ↓
 색상 + depth 버퍼 생성          머리 움직임에 맞춰
                                이전 프레임을 보정하여 표시
```

1. **앱이 프레임을 렌더링**: vertex shader가 각 splat의 위치·색상·크기를 계산하고, fragment shader가 블렌딩하여 색상 + depth 버퍼를 생성
2. **Compositor**: 여러 앱/윈도우의 렌더 결과를 합성
3. **Reprojection**: 렌더링 시점과 실제 표시 시점 사이의 머리 움직임을 depth 버퍼 기반으로 보정

### GPU가 하는 일 (매 프레임)

1.15M splats 기준으로 매 프레임:

| 단계 | 작업 | 비용 |
|------|------|------|
| **Depth Sort** | 1.15M splats를 카메라 거리순 정렬 (back-to-front) | CPU: 70~105ms |
| **Vertex Shader** | 각 splat의 3D 위치 → 2D 화면 좌표 변환, covariance 계산 | GPU |
| **Fragment Shader** | 각 splat의 alpha 블렌딩 렌더링 | GPU |
| **Depth Buffer** | reprojection용 depth 값 기록 | GPU |
| **× 2 (Stereo)** | 양안 렌더링이므로 위 과정 2회 | GPU |

### 프레임 예산

- Vision Pro VSYNC: **90fps → 프레임 예산 11.11ms**
- 실측 GPU command buffer 시간: **55~91ms** (때때로 100ms+)
- **프레임 예산을 5~9배 초과**

### 왜 흔들리는가

```
정상 상태 (11ms 이내):
  렌더링 → depth 정확 → reprojection 정확 → 부드러운 화면

현재 상태 (55~91ms):
  렌더링 지연 → 오래된 depth로 reprojection → 보정 부정확 → 흔들림
                                              └→ GPU 과점유로 시스템 전체 영향 → 윈도우도 흔들림
```

**핵심**: GPU가 3DGS 렌더링에 과도한 시간을 소모하여:
1. **reprojection 품질 저하**: 오래된/부정확한 depth 버퍼로 머리 움직임 보정이 부정확
2. **시스템 전체 영향**: GPU를 3DGS가 과점유하여 Vision Pro의 시스템 렌더링(윈도우, compositor)에도 영향

### 화면 녹화로 구분하는 진단법

화면 녹화는 **렌더링된 프레임**을 캡처하지, **reprojection 후 결과**는 캡처하지 않는다. 이를 이용해 문제 레벨을 구분 가능:

| 화면 녹화 결과 | 의미 | 상태 |
|---------------|------|------|
| 떨림 안 잡힘 | 렌더 프레임은 정상, **reprojection 아티팩트** | GPU가 느리지만 프레임은 생성됨 |
| 떨림 잡힘 | **렌더 프레임 자체가 깨짐** | GPU 임계점 초과, 프레임 생성 실패 |

테스트 결과:
- `highQualityDepth = false`: 녹화에 안 잡힘 → reprojection 문제 (현재 상태)
- `highQualityDepth = true`: 녹화에 잡힘 → GPU 부하 추가로 임계점 초과하여 렌더 자체 실패

---

## Investigation: SampleApp vs SharpMemory

MetalSplatter 라이브러리의 SampleApp과 SharpMemory 앱의 차이를 분석하여 성능 차이 원인을 추적했다.

### 동일한 부분

| 항목 | 비고 |
|------|------|
| SplatSorter.swift | upstream 원본과 100% 동일 |
| SplatRenderer.swift | upstream 원본과 100% 동일 |
| CompositorServices 설정 | depthFormat, colorFormat, foveation, layout 모두 동일 |
| maxSimultaneousRenders | 3 (동일) |
| inFlightSemaphore | 3 (동일) |

### 차이점

#### 1. `highQualityDepth`

| | SampleApp | SharpMemory |
|---|-----------|-------------|
| 값 | `true` (기본값) | `false` (명시적) |

- `true`: GPU 부하 ~5% 증가, depth 버퍼 품질 향상 → reprojection 부드러움
- 프레임 예산 내에서는 `true`가 유리하지만, 이미 초과한 상태에서는 역효과
- **테스트**: `true`로 변경 시 흔들림 악화 (녹화에도 잡힘 → 렌더 자체 실패)

#### 2. `encodePresent` 호출 조건

| | SampleApp | SharpMemory |
|---|-----------|-------------|
| 호출 | 항상 | render 성공 시에만 |

- SampleApp: `render()`가 거의 항상 성공하므로 조건 분기 불필요
- SharpMemory: sort timeout으로 `render()`가 false 반환 가능
- **테스트**: 항상 호출로 변경 시 악화 — depth 없는 빈 프레임이 reprojection을 완전히 깨뜨림

#### 3. Hand Tracking

| | SampleApp | SharpMemory (이전) | SharpMemory (현재) |
|---|-----------|-------------------|-------------------|
| 방식 | 없음 | ARKit HandTrackingProvider | Spatial Events API (`onSpatialEvent`) |
| GPU 오버헤드 | 없음 | **높음** (시스템 ML 파이프라인) | 없음 (compositor 내장) |

- **Attempt #14에서 확인**: HandTrackingProvider를 ARSession에 등록하는 것 자체가 시스템 GPU 리소스를 소모하여 렌더링 불안정의 주요 원인이었음
- **현재**: `LayerRenderer.onSpatialEvent`로 전환하여 HandTrackingProvider 완전 제거

---

## Sort Pipeline Deep Dive

### 정렬 알고리즘

`SplatSorter.swift`의 `performSort()`:

```
Phase 1: Depth 계산 (CPU)
  → 1.15M splats 순회, 각 splat과 카메라 간 거리² 계산

Phase 2: 정렬 (CPU)  
  → Swift stdlib introsort (O(n log n)), ~20M 비교 연산

Phase 3: Index Buffer 기록
  → sorted 순서대로 Metal buffer에 ChunkedSplatIndex 기록

Phase 4: Buffer 유효화
  → 렌더러가 사용할 수 있도록 valid 플래그 설정
```

### Sort Timeout과 프레임 드롭

`SplatRenderer.render()`에서 sort 결과를 기다리는 흐름:

```swift
// 1. 즉시 시도
var splatIndexBuffer = sorter.tryObtainSortedIndices()

// 2. 없으면 sortTimeout까지 대기 (10ms 간격 폴링)
if splatIndexBuffer == nil && sortTimeout > 0 {
    while splatIndexBuffer == nil && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
        splatIndexBuffer = sorter.tryObtainSortedIndices()
    }
}

// 3. 여전히 없으면 프레임 드롭
guard let splatIndexBuffer else { return false }
```

- 기본 `sortTimeout`: 0.1초
- CPU sort: 70~105ms → timeout 내에 완료 못할 수 있음 → `return false` → 프레임 드롭

---

## Attempts and Results

| # | 시도 | 변경 내용 | 결과 | 상태 |
|---|------|----------|------|------|
| 1 | Release 빌드 + 디버거 미연결 | Xcode Stop 후 홈에서 직접 실행 | 주기적 깜빡임 해결 | ✅ 필수 |
| 2 | `highQualityDepth = true` | GPU depth 품질 향상 | 흔들림 악화 (녹화에도 잡힘) | ❌ 되돌림 |
| 3 | `encodePresent` 항상 호출 | SampleApp 방식으로 변경 | 화면 전체 깜빡임 악화 | ❌ 되돌림 |
| 4 | Sort throttling | position/angle threshold + min interval | 작은 움직임 개선, 큰 움직임 여전 | ❌ upstream 복원 |
| 5 | Pre-allocated GPU buffers | index/vertex buffer 사전 할당 | 로딩 시 개선 | ✅ 유지 |
| 6 | World-locked model transform | 초기 device anchor 기준 고정 | 모델 위치 안정화 | ✅ 유지 |
| 7 | `sortTimeout: 0.0` | sort 대기 없이 이전 결과 즉시 사용 | 흔들림 여전 (GPU 렌더 자체가 원인) | ✅ 유지 |
| 8 | Low-opacity splat 필터링 | opacity ≤ 0.01 제거 | ml-sharp 출력에 저 opacity splat 없음 (0 removed) | ❌ 효과 없음, 제거 |
| 9 | `sortTimeout: 0.0` 제거 | SampleApp 기본값(0.1) 복원 | 흔들림 변화 없음 | ✅ upstream 일치 |
| 10 | `renderLoop` paused 복귀 시 `return` 추가 | SampleApp 패턴: `waitUntilRunning()` 후 return으로 루프 재진입 | 프레임 타이밍 재동기화 | ✅ 유지 |
| 11 | TestFlight 배포 테스트 | Archive → TestFlight로 App Store 빌드 파이프라인 적용 | 흔들림 여전 → 빌드 파이프라인이 원인 아님 | ❌ 효과 없음 |
| 12 | SampleApp 패턴 3종 동시 적용 | ① `highQualityDepth=true` ② 빈 프레임 present ③ `encodePresent` 항상 호출 | 흔들림 여전 + 화면 전체 사라짐 현상 | ❌ 되돌림 |
| 13 | Phase 0: #12 되돌림 + highQualityDepth=true 유지 | `splatCount>0` guard 복원, `encodePresent` 조건부 복원, highQualityDepth default(true) 유지 | 흔들림 여전 — 효과 없음 | ❌ 효과 없음 |
| 14 | Phase 0.5: Hand tracking 비활성화 | `updateGestures()` 주석 처리 + ARSession에서 handTracking provider 제거 | **큰 개선**: 화면 전체 사라짐 없음, 모델 떨림은 있으나 훨씬 안정적 | ✅ 원인 확인 |

### Attempt #14 후속: Hand Tracking 대체 방안

Phase 0.5에서 HandTrackingProvider를 완전히 제거하면 큰 개선이 확인되었지만, 제스처 상호작용이 필요. HandTrackingProvider의 GPU 오버헤드 없이 핀치 제스처를 사용할 방법을 조사했다.

#### 시도 A: HandTrackingProvider를 별도 Task로 분리

- **변경**: `updateGestures()`를 렌더 스레드에서 제거하고, `handTracking.anchorUpdates` async sequence로 별도 Task에서 처리
- **결과**: ❌ Phase 0.5보다 다시 흔들림 심해짐, 화면 사라짐 재발
- **원인**: HandTrackingProvider의 GPU 오버헤드는 **어느 스레드에서 읽는지**가 아니라 **ARSession에 등록하는 것 자체**에서 발생. 시스템 레벨 ML 핸드 트래킹 파이프라인이 GPU 리소스를 소모

#### 시도 B: `LayerRenderer.onSpatialEvent` (Spatial Events API)

- **발견**: CompositorServices의 `_CompositorServices_SwiftUI` 프레임워크에 `onSpatialEvent` API 존재
- **원리**: visionOS compositor의 내장 핸드 트래킹을 사용하여 시스템 레벨 핀치 이벤트를 수신. ARKit HandTrackingProvider 없이 동작하므로 추가 GPU 오버헤드 없음
- **구현**:
  - `import _CompositorServices_SwiftUI` + `import SwiftUI` 추가
  - `layerRenderer.onSpatialEvent` 콜백으로 `SpatialEventCollection` 수신
  - `event.inputDevicePose?.pose3D.position`으로 핀치 위치 추출
  - 한 손 핀치 → Y축 회전, 양 손 핀치 → 스케일 (기존과 동일한 제스처 로직)
  - HandTrackingProvider 완전 제거, ARSession은 WorldTrackingProvider만 사용
- **결과**: ✅ 핸드트래킹 동작 확인. 렌더링 안정성은 추가 테스트 필요
- **상태**: 현재 적용 중

| # | 시도 | 변경 내용 | 결과 | 상태 |
|---|------|----------|------|------|
| 15A | Hand tracking → 별도 Task | anchorUpdates async sequence 사용 | 흔들림 재발 — 등록 자체가 GPU 부하 | ❌ 되돌림 |
| 15B | Spatial Events API | `onSpatialEvent`로 시스템 핀치 사용, HandTrackingProvider 완전 제거 | 핸드트래킹 동작, 기존 HandTrackingProvider보다 개선되었으나 Phase 0.5보다 불안정 | 🔄 추가 조사 |
| 15C | onSpatialEvent 격리 테스트 | `setupSpatialEvents()` 호출만 주석 처리 (import 등은 유지) | **Phase 0.5와 동일 안정성** — 화면 사라짐 없음, 모델만 약간 떨림, 윈도우 안정 | ✅ 원인 확인 |

#### 시도 C: onSpatialEvent 격리 테스트 결과 분석

`setupSpatialEvents()` 호출만 주석 처리하고 나머지(import SwiftUI, 메서드 정의 등)는 그대로 유지한 상태에서 테스트.

**결과**: Phase 0.5와 동일한 안정성
- 화면 전체 사라짐: 없음
- 모델 떨림: 머리 움직일 때 약간 (Phase 0.5와 동일 수준)
- 윈도우 흔들림: 없음

**결론**: `layerRenderer.onSpatialEvent` 콜백을 **등록하는 것 자체**가 compositor 레벨에서 추가 처리를 활성화하여 GPU 부하를 발생시킴. HandTrackingProvider보다는 적은 부하이지만, 1.15M splats 렌더링에서 프레임 예산(11ms)이 이미 빠듯한 상황에서 화면 사라짐을 유발할 정도의 영향.

**GPU 오버헤드 비교**:

| 방식 | GPU 오버헤드 | 화면 사라짐 | 모델 떨림 |
|------|------------|-----------|----------|
| HandTrackingProvider (ARKit) | 높음 | 심함 | 심함 |
| onSpatialEvent (Compositor) | 중간 | 가끔 발생 | 중간 |
| 없음 (Phase 0.5) | 없음 | 없음 | 약간 |

### 테스트 환경 (Attempt #12 기준)

- **디바이스**: Apple Vision Pro
- **빌드**: Release 모드, Xcode에서 디버거 미연결 (홈에서 직접 실행)
- **PLY 파일**: 1.15M splats (ml-sharp 출력)
- **MetalSplatter**: upstream 최신 (1.0.1, 커밋 `71ff248`) 과 100% 동일 확인됨
- **SampleApp 비교**: 로컬 빌드 SampleApp도 동일하게 흔들림 발생
- **App Store MetalSplatter (scier 1.2.x)**: 동일 PLY 파일로 부드럽게 렌더링됨

### 주요 교훈

- **`encodePresent` 항상 호출은 위험**: render 실패 시 depth 없는 빈 프레임을 present하면 reprojection이 완전히 깨짐. SampleApp에서 동작하는 이유는 render가 거의 항상 성공하기 때문
- **`highQualityDepth`는 프레임 예산 내에서만 유효**: 이미 예산을 초과한 상태에서 GPU 부하를 추가하면 reprojection 아티팩트에서 렌더 실패로 악화
- **`sortTimeout: 0.0`으로 프레임 드롭은 줄지만 근본 해결 아님**: GPU 렌더링 자체가 11ms를 초과하는 게 진짜 원인
- **SampleApp 패턴 3종 조합도 효과 없음**: `highQualityDepth=true` + 빈 프레임 present + 항상 encodePresent를 동시 적용해도 흔들림 해결 안 됨. 오히려 화면 전체가 사라졌다가 다시 나타나는 증상 발생
- **TestFlight 빌드도 효과 없음**: App Store 빌드 파이프라인(Metal shader pre-compilation, App Thinning 등)은 원인이 아님
- **라이브러리 코드 차이 아님**: SplatSorter, SplatRenderer, shader 모두 upstream과 100% 동일 확인. SampleApp 로컬 빌드도 동일하게 흔들림

### 미해결 의문

- **App Store MetalSplatter 1.2.x는 왜 부드러운가?**: 동일 라이브러리, 동일 PLY, 동일 디바이스인데 App Store 버전만 부드럽게 동작. scier는 "추가 최적화 없다"고 답변. 빌드 파이프라인 차이도 TestFlight 테스트로 배제됨. 근본 원인 불명.
- **iOS 26 SDK 차이?**: scier의 App Store 1.2.x가 iOS 26 SDK로 빌드되었다고 확인. 우리도 동일 SDK 사용 중이므로 이것도 원인 아님.

---

## Solution Strategy

### Phase 1: SampleApp 패턴 매칭 (완료 — 효과 없음)

`sortTimeout`, `highQualityDepth`, `encodePresent`, `renderLoop return` 등 SampleApp과의 코드 차이를 모두 맞춰봤으나 흔들림 해결 안 됨.

### Phase 2: Frustum Culling (완료 — 부분 효과)

CPU sort 단계에서 카메라 시야(frustum) 밖의 splats를 제거하여 sort 및 GPU 렌더링 대상을 줄임.

**구현 위치**: `SplatSorter.swift` — `performSort()` Phase 1에서 VP matrix를 사용한 clip-space 판정

**결과**:
- 부분 시야 (50-60% culled): **90 FPS** — 잘 동작
- 정면 시야 (0% culled): **30 FPS** — frustum culling이 도움 안 됨

**발생한 이슈와 해결**:

1. **frustumCullingReady 데드락**
   - 버그: `doFrustumCull = frustumCullingReady && hasMatrices` → `frustumCullingReady`가 true가 되려면 `doFrustumCull`이 이미 true여야 함 → 영원히 활성화 불가
   - 해결: `doFrustumCull = hasMatrices` (matrices 있으면 항상 시도)

2. **초기 모델 사라짐 (99→100% culled)**
   - 원인: World tracking 초기화 시 VP matrix가 부정확 → 거의 모든 splat이 frustum 밖으로 판정 → 43개만 visible인 상태에서 `frustumCullingReady = true` 설정됨
   - 해결: Warmup 기간 (15회 sort) + 최소 visible 비율 5% 검증
   ```swift
   private var sortCountWithMatrices: Int = 0
   private static let frustumCullingWarmupSorts = 15
   private static let frustumCullingMinVisibleRatio: Float = 0.05
   ```

**한계**: 정면 시야에서 모든 splat이 frustum 안에 있으면 culling 효과 없음 → GPU 렌더링 시간이 병목.

### Phase 3: GPU 렌더링 부하 감소 (완료 — 문제 해결 ✅)

정면 시야에서 1.15M splats → GPU 33ms → 30 FPS 문제를 해결하기 위해 4단계 최적화를 계획하고 순차 테스트.

**핵심 발견**: 30 FPS의 원인은 CPU sort가 아니라 **GPU vertex shader 워크로드**. Sort는 백그라운드 병렬 실행되므로 FPS에 직접 영향 없음.

```
500K splats → GPU ~11ms → 90 FPS ✅
1.15M splats → GPU ~33ms → 30 FPS ❌
```

외부 분석 문서(compass_artifact.md)를 참고하여 최적화 전략을 수립하고, 각 단계를 개별 테스트.

#### Step 1: Dynamic Render Quality = 0.6 — ❌ 효과 없음

visionOS 26의 `layerRenderer.renderQuality` API를 사용하여 fragment 해상도를 60%로 낮춤.

**변경 파일**:
- `SplatConfiguration.swift`: `maxRenderQuality = .init(0.8)` (ceiling)
- `SplatSceneRenderer.swift`: `layerRenderer.renderQuality = .init(0.6)` (runtime)

**결과**: 정면 시야에서 여전히 30 FPS. **원인**: 이 워크로드는 **vertex-bound** (1.15M vertex shader 호출 + SH 평가)이지 fragment-bound가 아님. `renderQuality`는 fragment 해상도만 줄이므로 효과 없음.

**처리**: 코드 유지 (해가 되지 않으므로). 향후 fragment-bound 씬에서 도움 가능.

#### Step 2: SH3 → SH1 다운그레이드 — ✅ 적용

PLY 로드 시 Spherical Harmonics degree를 SH3에서 SH1으로 낮춤.

**변경 파일**:
- `SplatChunk.swift`: `maxSHDegree` 파라미터 추가
  ```swift
  public init(device: MTLDevice, from points: [SplatPoint],
              maxSHDegree: SHDegree = .sh3) throws {
      let detectedDegree = points.first?.color.shDegree ?? .sh0
      let shDegree = min(detectedDegree, maxSHDegree)
      // ...
  }
  ```
- `SplatSceneRenderer.swift`: `maxSHDegree: .sh1` 전달

**효과**:
- GPU vertex shader SH 계산 비용 감소
- SH 계수 메모리 대역폭: 45 Float16/splat → 9 Float16/splat (5x 감소)
- 시각적 영향: 뾰족한 specular 반사만 손실 (대부분 씬에서 invisible)

#### Step 3: Opacity Pruning — ❌ 효과 없음

`opacity < 0.01`인 splats를 로드 시 제거.

**결과**: `1157439 → 1157439 (0 removed)` — 이 PLY 파일에는 저 opacity splat이 존재하지 않음.

**처리**: 코드 제거. 다른 PLY에서는 효과 있을 수 있으나, ml-sharp 출력에서는 해당 없음.

#### Step 4: Distance-based Splat Count Cap — ❌ 시각적 문제

Sort 후 가장 먼 splats를 잘라서 GPU에 전달하는 splat 수를 제한.

**구현**: `SplatSorter.swift` Phase 2.5 (sort 후, buffer write 전)
```swift
let maxGPUSplats = 500_000
let cappedCount = min(visibleSplatCount, maxGPUSplats)
let startOffset = visibleSplatCount - cappedCount  // 가장 먼 splats skip
```

**테스트 결과**:

| Cap | FPS | 시각적 품질 |
|-----|-----|-----------|
| 500K | 90 | ❌ 모델 정면부 완전 사라짐 (57% 절단) |
| 800K | 45 | ❌ 여전히 모델 일부 누락 + FPS도 미달 |

**문제**: 거리 기반 cap은 "절단면"을 만듦. 3DGS에서 splats는 볼륨 전체에 분포하므로, 거리로 자르면 항상 눈에 보이는 단면이 생김. 어떤 cap 값이든 FPS와 시각적 품질 사이에 수용 가능한 균형점이 없음.

**처리**: 코드 제거, 대안 접근법으로 전환.

#### 최종 해결: Scale-based Pruning — ✅ 문제 해결

거리 기반 런타임 cap 대신, **로드 시 가장 작은 splats를 제거**하는 scale-based pruning 적용.

**원리**:
- 각 splat의 볼륨(sx × sy × sz) 계산
- 볼륨 기준으로 정렬하여 가장 작은 splats부터 제거
- 절단면 없이 균일하게 밀도 감소
- 작은 splat = 시각적 기여 최소 (미세한 디테일)

**구현** (`SplatSceneRenderer.swift` `load()`):
```swift
let maxSplatCount = 500_000
if points.count > maxSplatCount {
    var volumes = points.map { point -> Float in
        let s = point.scale.asLinearFloat
        return s.x * s.y * s.z
    }
    volumes.sort()
    let threshold = volumes[points.count - maxSplatCount]
    points.removeAll { point in
        let s = point.scale.asLinearFloat
        return s.x * s.y * s.z < threshold
    }
}
```

**최종 결과**:

| 지표 | 최적화 전 (1.15M) | 최적화 후 (500K) |
|------|-----------------|----------------|
| 정면 FPS | 30 | **90** |
| 부분 시야 FPS | 90 (frustum culling) | 90 |
| 떨림/깜빡임 | 심함 | **없음** |
| Frames Skipped | 다수 | **0** |
| Sort 시간 | 70-100ms | **33-37ms** |
| 시각적 품질 | 원본 | 절단면 없이 완전한 모델 |
| 메모리 사용 | 8.83MB (splat buffer) | 3.81MB |

**간헐적 45 FPS 구간**: visionOS compositor의 frame pacing에 의한 정상 동작. GPU가 11ms 데드라인을 약간 초과하면 자동으로 다음 tier(90/2 = 45 FPS)로 내림. 렌더링 자체의 문제 아님.

---

## 현재 적용된 최적화 전체 목록

떨림 이슈 해결 과정에서 시도한 최적화 중 최종적으로 코드에 남아있는 항목들.

### 핵심 (제거 불가)

| # | 최적화 | 파일 | 설명 |
|---|--------|------|------|
| 1 | **View-Dependent Importance Capping** | `SplatSorter.swift` | 매 프레임 `opacity / distance²` 기준 상위 500K만 GPU에 전달. 로드 시 pruning 대체 (Phase 4에서 전환) |
| 2 | **Frustum Culling** | `SplatSorter.swift` | CPU sort 단계에서 VP matrix로 frustum 밖 splats 제거. 부분 시야에서 50-65% culled |
| 3 | **Frustum Culling Warmup** | `SplatSorter.swift` | 15회 sort warmup + 최소 5% visible 검증. 초기 VP matrix 부정확으로 인한 모델 사라짐 방지 |
| 4 | **Shader Frustum Check** | `SplatProcessing.metal` | vertex shader에서 SH/covariance 계산 전 early cull |
| 5 | **Spatial Events API** | `SplatSceneRenderer.swift` | `onSpatialEvent`로 핀치 이벤트 수신. HandTrackingProvider 완전 제거 → GPU 오버헤드 해소 |
| 6 | **World Tracking Warmup** | `SplatSceneRenderer.swift` | world tracking `.running` 상태까지 최대 1초 대기 후 render loop 시작 |
| 7 | **encodePresent 항상 호출** | `SplatSceneRenderer.swift` | render 성공/실패 무관하게 모든 drawable에 present. compositor 요구사항 |
| 8 | **VP Matrix Passing** | `SplatRenderer.swift` | 첫 번째 viewport의 viewMatrix/projectionMatrix를 sorter에 전달. frustum culling 전제조건 |
| 9 | **Foveation 활성화** | `SplatConfiguration.swift` | Vision Pro의 foveated rendering 활성화. Apple 권장 설정 |
| 10 | **Sort Completion Logging** | `SplatSceneRenderer.swift` | sort 시간, visible/total, culled% 로깅. 성능 모니터링용 |
| 11 | **C++ std::sort + nth_element** | `SplatSorter.swift`, `SortBridge.mm` | Swift closure sort → C++ UInt64 packed key sort. Double sort → nth_element O(n) + sort O(k log k). Sort 시간 5-6x 개선 (122-175ms → 26-29ms) |

### 시도 후 폐기한 최적화

| # | 최적화 | 이유 |
|---|--------|------|
| 1 | Dynamic Render Quality 0.6 | vertex-bound 워크로드라 fragment 해상도 감소 효과 없음. 코드 제거 |
| 2 | SH3 → SH1 다운그레이드 | Scale pruning만으로 90 FPS 달성. SH 다운그레이드는 시각적 품질만 낮추고 FPS 개선 미미. 코드 제거 (SplatChunk의 maxSHDegree 파라미터는 향후 활용 가능성을 위해 유지하되 기본값 SH3 사용) |
| 3 | Opacity Pruning | ml-sharp 출력 PLY에 저 opacity splat 없음 (0 removed). 효과 없어 미적용 |
| 4 | Distance-based Splat Count Cap | 거리 기반 런타임 cap은 절단면을 만들어 모델이 잘려 보임. Scale pruning으로 대체 |
| 5 | Scale-based Pruning (load-time) | 떨림은 해결하나 57% 영구 제거로 글자/디테일 손실. View-dependent importance capping으로 대체 |
| 6 | Importance Pruning (opacity × volume, load-time) | metric 개선에도 65만개 영구 제거 자체가 품질 손실 유발. View-dependent capping으로 대체 |

---

## Phase 4: 디테일 손실 개선 (진행 중)

### 문제 발견

Scale pruning(1.15M → 500K)으로 떨림은 해결되었으나, **57%의 splat을 영구 제거**하면서 시각적 품질 저하 발생:
- 글자/텍스트가 사라지거나 읽기 어려움
- 가장자리, 디테일한 부분이 blurry하게 보임
- App Store 레퍼런스 앱 대비 선명도 차이 확인됨

### 원인 분석

렌더링 파이프라인 설정(SH3, 32bit depth, shader, foveation 등)은 모두 최적 상태. **순수하게 splat 부족이 원인**.

글자/텍스트를 구성하는 splats 특성:
- 크기가 매우 작음 (볼륨 ↓)
- 불투명도가 높음 (opacity ↑)
- 순수 볼륨 기준 pruning에서 가장 먼저 제거됨

### 시도한 개선

#### Step A: Importance-based Pruning (opacity × volume) — 부분 개선

로드 시 pruning metric을 `volume` → `opacity × volume`으로 변경.

```swift
let importance = point.opacity.asLinearFloat * s.x * s.y * s.z
```

**결과**: 이론적으로 작지만 불투명한 splats(텍스트)를 보존해야 하나, 65만개를 제거하는 것 자체가 너무 공격적. 글자 복원 안 됨, 디테일 여전히 blurry.

**한계**: pruning metric을 어떻게 바꿔도 **57% 영구 제거**는 품질 손실 불가피.

#### Step B: View-Dependent Importance Capping (현재 적용 중) — 테스트 필요

**핵심 아이디어**: 로드 시 pruning을 제거하고 **1.15M 전부 로드**. 매 프레임 sorter가 **시각적 중요도 상위 500K만 선택**하여 GPU에 전달.

**동작 원리**:
```
로드: 1.15M splats 전부 메모리에 보유

매 프레임 Sort:
  Phase 1: frustum culling + importance 계산
    importance = opacity / distance²
    (가까울수록, 불투명할수록 중요)
  
  Phase 1.5: importance capping (신규)
    visible > 500K이면 → importance 내림차순 정렬 → 상위 500K 선택
  
  Phase 2: 선택된 500K를 depth 정렬 (alpha blending 순서)
  
  Phase 3: index buffer 기록
```

**변경 파일**:

| 파일 | 변경 |
|------|------|
| `SplatSceneRenderer.swift` | Load-time pruning 제거, 1.15M 전부 로드 |
| `SplatSorter.swift` | `SplatReferenceAndDepth`에 `importance` 필드 추가, `maxRenderCount` 속성 추가, Phase 1.5 importance capping 로직 |

**기대 효과**:
- 가까이서 글자를 볼 때: 텍스트 splats의 distance² 작음 → importance 높음 → 500K에 포함
- 멀리서 전체를 볼 때: 작은 splats는 어차피 서브픽셀 → 자연스럽게 제외
- 절단면 없음 (importance 기반 선택이므로 공간적 경계 없음)

**잠재 리스크**:
- Sort 시간 증가: 1.15M 순회(2.3x) + importance sort → frustum culling이 상쇄할지 테스트 필요
- 메모리 증가: splat buffer 3.81MB → 8.83MB (Vision Pro 16GB 대비 무시 가능)
- Threshold 근처 splats의 프레임 간 popping 가능성

**디바이스 테스트 결과**:

- FPS: 88-92 (안정적 90 FPS), Frames Skipped: 0
- 가까운 디테일/글자: 이전보다 개선됨
- **문제**: 중간거리 이상의 뒷배경이 완전히 사라짐. `opacity / distance²` metric이 가까운 splats를 과도하게 우선하여 먼 배경 splats가 500K 예산에서 제외됨
- Sort 시간: 122-175ms (이전 load-time pruning 대비 3-5배 증가). 원인: Phase 1.5에서 1.18M 전체를 importance 기준 full sort (O(n log n))
- **결론**: 500K splat 예산으로는 1.18M 모델을 앱스토어 레퍼런스 수준으로 표현 불가. metric을 어떻게 조정해도 58% 제거는 품질 손실 불가피

---

## Phase 5: Sort 파이프라인 구조 개선 (진행 중)

### 문제 인식

Phase 4의 view-dependent importance capping은 올바른 접근이었으나, sort 시간이 122-175ms로 증가하면서 maxRenderCount를 올릴 수 없었다. 딥리서치 분석 결과, **pruning으로는 품질-성능 균형점이 없으며, sort 비용 자체를 구조적으로 해결**해야 한다는 결론.

### Step A: C++ std::sort + nth_element (double sort 제거) — ✅ 적용

Swift의 `Array.sort(by:)` closure 기반 정렬을 C++ `std::sort`로 교체하고, importance capping의 full sort를 `std::nth_element`로 O(n) partition으로 변환.

**변경 파일**:

| 파일 | 변경 |
|------|------|
| `SortBridge/include/SortBridge.h` | **신규** — C 인터페이스 헤더 (`sb_sort_u64`, `sb_nth_element_u64`) |
| `SortBridge/src/SortBridge.mm` | **신규** — C++ `std::sort`, `std::nth_element` 래퍼 |
| `Package.swift` | SortBridge C target 추가, MetalSplatter 의존성에 포함 |
| `SplatSorter.swift` | `SplatReferenceAndDepth` struct → UInt64 packed key, double sort → nth_element + single sort |

**핵심 구현**:

```
데이터 구조 변경:
  SplatReferenceAndDepth (32B/entry) → UInt64 packed key (8B/entry)
  - importance key: (flipFloat(importance) << 32) | flatIndex
  - depth key: (~flipFloat(depth) << 32) | flatIndex

Sort 알고리즘 변경:
  이전: Swift Array.sort × 2 (importance O(n log n) + depth O(n log n))
  이후: C++ nth_element O(n) + C++ std::sort O(k log k)
```

**성능 결과**:

| 지표 | 이전 (Swift double sort) | 이후 (C++ nth_element + sort) | 개선 |
|------|------------------------|-------------------------------|------|
| Sort 시간 (800K visible) | 122-175ms | **26-29ms** | **5-6x** |
| Sort 시간 (부분 시야) | — | 2-18ms (visible 수에 비례) | — |
| FPS (800K) | 30-100 진동 | 45-91 (안정적 번갈아) | 개선 |
| Frames Skipped | 0 | 0 | 유지 |

**개선 원인 분석**:
1. **Swift closure 오버헤드 제거**: Swift `sort(by:)` closure 호출마다 witness table 경유. C++ `std::sort`는 인라인 비교로 2-3x 빠름
2. **nth_element O(n)**: importance capping에서 full sort O(n log n) → partition O(n). 1.18M 기준 ~20M 비교 → ~1.18M 비교
3. **캐시 효율**: 32B struct → 8B UInt64. Sort 중 hot set 9.4MB (M2 L2 16MB에 fit) vs 이전 37MB (cache thrash)

### Step A-1: depthKeys aliasing 버그 수정 — ✅ 적용

**증상**: Step A 적용 후 splat들이 개별적으로 깜빡거리며 사라졌다 나타남. 모델 전체에서 큰 영역이 누락.

**원인**: Phase 1.5에서 nth_element 후 선택된 splat들의 depth key를 복사할 때 aliasing 발생.

```swift
// BUG: 같은 버퍼에서 읽기/쓰기 동시 발생
for i in 0..<renderCount {
    let flatIdx = Self.unpackFlatIndex(importanceKeys[pivotIndex + i])
    depthKeys[i] = depthKeys[Int(flatIdx)]  // flatIdx < i 이면 이미 덮어쓴 값을 읽음
}
```

`flatIdx`가 현재 `i`보다 작은 경우, `depthKeys[flatIdx]`는 이미 이전 iteration에서 다른 값으로 덮어씌워진 상태. 결과적으로 잘못된 depth key가 Phase 2 sort에 전달되어:
- 잘못된 splat index 참조 → 깜빡거림
- 일부 splat이 아예 참조되지 않음 → 영역 누락

**수정**: 별도 임시 버퍼(`sortKeysTemp`)를 추가하여 aliasing 없이 복사.

```swift
// FIX: temp 버퍼로 안전하게 복사
let tempKeys = sortKeysTemp!.baseAddress!
for i in 0..<renderCount {
    let flatIdx = Self.unpackFlatIndex(importanceKeys[pivotIndex + i])
    tempKeys[i] = depthKeys[Int(flatIdx)]
}
depthKeys.update(from: tempKeys, count: renderCount)
```

**결과**: splat 깜빡거림 완전 해소, 영역 누락 해소, 앞부분 디테일 양호, 렌더링 떨림 없음. 배경은 maxRenderCount(800K) 예산 한계로 일부 잘림 → maxRenderCount 1M으로 증가하여 테스트 예정.

---

### 시도하지 않은 / 향후 최적화

| 최적화 | 예상 효과 | 비고 |
|--------|----------|------|
| ~~Partial Selection (nth_element)~~ | ~~importance sort O(n log n) → O(n)~~ | ✅ **Phase 5 Step A에서 완료**. C++ `std::nth_element` 적용, sort 122-175ms → 26-29ms |
| **maxRenderCount 증가 (45 FPS 허용)** | 800K → 1M | 45 FPS(22ms 예산) 허용 시 배경 복원 가능. Phase 5에서 sort 최적화 완료로 실현 가능해짐. 테스트 중 |
| GPU Radix Sort | CPU 70ms → GPU ~1ms | CPU sort는 백그라운드 실행이라 FPS에 직접 영향 없음. 단, sort 지연으로 인한 stale 렌더 문제는 개선 가능 |
| Compute Culling Pass | Sub-pixel + stereo frustum culling on GPU | 현재 CPU frustum culling으로도 부분 시야에서 충분 |
| Tile-based Compute Rasterizer | 기존 raster pipeline 대체 | 대규모 구조 변경 필요 |
| Adaptive maxSplatCount | 실시간 FPS 모니터링으로 cap 조절 | FPS 여유에 따라 동적으로 splat 수 조절 |

---

## Pruning/Capping 방법 종합 비교

여태까지 시도한 모든 splat 감소 방법을 시간순으로 정리.

| # | 방법 | 기준 (metric) | 적용 시점 | 목표 수 | 결과 | 비고 |
|---|------|-------------|----------|---------|------|------|
| 1 | **Scale-based Pruning** | `sx × sy × sz` (볼륨) | 로드 타임 | 500K | 떨림 해결 ✅, 디테일 손실 ❌ | Phase 3 최종 해결책이었으나 Phase 4에서 폐기 |
| 2 | **Opacity Pruning** | `opacity < 0.01` 제거 | 로드 타임 | — | ml-sharp PLY에서 0개 제거, 효과 없음 ❌ | PLY 파일 특성상 해당 없음 |
| 3 | **Distance-based Splat Count Cap** | 카메라 거리 (가장 먼 splat 제거) | 런타임 (sorter) | 500K/800K | 절단면 아티팩트 ❌ | 모델 일부가 잘려 보임, 어떤 값이든 수용 불가 |
| 4 | **Importance-based Pruning** | `opacity × volume` | 로드 타임 | 500K | 여전히 blurry ❌ | metric 개선에도 57% 영구 제거 자체가 품질 손실 |
| 5 | **View-Dependent Importance Capping** | `opacity / distance²` | 런타임 (sorter, 매 프레임) | 500K→800K→1M | 현재 적용 중 🔄 | 최적 maxRenderCount 탐색 중 |

### View-Dependent Importance Capping — maxRenderCount 테스트 결과

| maxRenderCount | Sort 방식 | FPS | 안정성 | 배경 | 디테일 | 비고 |
|---------------|----------|-----|--------|------|--------|------|
| 500K | Swift double sort | 88-92 (90) | ✅ 안정 | ❌ 사라짐 | ✅ 앞부분 개선 | `opacity / distance²`가 가까운 splat 과도 우선 |
| 800K | Swift double sort | 30-100 진동 | ❌ 불안정 | 🔄 부분 복원 | 🔄 중간 | GPU ~17ms + thermal throttle → FPS 진동 |
| 1M | Swift double sort | ~45 경계선 | ❌ 떨림 재발 | ✅ 복원 | ✅ 양호 | GPU ~22ms로 45 FPS 경계 초과 → 떨림 |
| **800K** | **C++ nth_element + sort** | **45-91** | **✅ 안정 (떨림 없음)** | **🔄 배경 잘림** | **✅ 앞부분 양호** | **Sort 26-29ms. aliasing 버그 수정 후 깜빡거림 해소** |
| **1M** | **C++ nth_element + sort** | **30-91** | **❌ 정면 떨림** | **✅ 배경 복원** | **✅ 양호** | **Sort 30-32ms. 정면(1M visible) 시 FPS 30으로 하락 → 떨림** |
| 1M + SH1 cap | C++ nth_element + sort | 30-91 | ❌ 정면 떨림 | ✅ 배경 복원 | ✅ 양호 | **효과 없음**: PLY가 이미 SH0 (SH 계수 없음). GPU ALU 절감 없음 |
| 1M + highQualityDepth=false | C++ nth_element + sort | 30-91 | ❌ 정면 떨림 | ✅ 배경 복원 | ✅ 양호 | **효과 없음**: 3-pass→1-pass 전환으로도 FPS 변화 없음. 병목은 fragment가 아닌 vertex processing |

**현재 상태**: SH1, highQualityDepth 모두 효과 없음. 병목은 순수 vertex shader 처리량 (1M×4vertices×covariance eigendecomposition×2eyes = 8M vertex invocations). Sort는 이미 별도 Task에서 비동기 실행 중 (off-thread 불필요).

**남은 옵션**:
1. maxRenderCount를 800K-900K 사이로 조절 (안정 FPS 확보, 배경 약간 잘림 감수)
2. GPU Radix Sort + Compute Shader 기반 렌더링 (vertex shader 우회) — 대규모 구조 변경
3. Adaptive maxRenderCount (FPS 모니터링으로 동적 조절)

---

## Phase 6: Importance Capping 비활성화 + App Store 앱 비교 (2026-04-21)

### 변경사항

#### 6-1. 핸드 제스처 시스템 리팩터 — ✅ 커밋 완료 (a435c5f)

**변경 내용**: 한 손 핀치 회전 → 양손 제스처 시스템으로 전환

| 파일 | 변경 |
|------|------|
| `GestureState.swift` | **전면 재작성** — 양손 제스처: scale + Y축 회전 + 드래그 동시 처리 |
| `SplatSceneRenderer.swift` | `handleSpatialEvents` 양손 핀치 전용으로 수정 |

**세부사항**:
- 회전: XZ 평면 방향 변화 기반, 방향 반전, 0.3x 감도
- 드래그: midpoint delta × 3.0 증폭
- 스케일: 두 손 거리 비율 기반, 0.1~5.0 범위

#### 6-2. maxRenderCount = .max (Importance Capping 비활성화) — ✅ 적용

**이유**: maxRenderCount(1M) 기반 capping이 splat pop-in/pop-out 아티팩트 유발. 보이는 모델 일부가 사라졌다 나타남.

**변경**: `SplatSorter.swift`에서 `maxRenderCount`를 `.max`로 설정 → 1.18M 전체 렌더.

#### 6-3. 핵심 발견: App Store MetalSplatter 앱 비교

**테스트 조건**: 동일 PLY 파일(1.18M splats), 동일 Vision Pro 디바이스

| | App Store 앱 (scier 1.2.x) | SharpMemory (오픈소스 기반) |
|---|---|---|
| 품질 | 원본 그대로 | 원본 그대로 |
| 안정성 | **완벽** (머리 흔들어도 떨림 없음) | 정면 30 FPS, 떨림 심함 |
| Capping | 없음 (품질 손실 없음) | .max (전체 렌더) |

**결론**: 오픈소스 라이브러리에 없는 최적화가 App Store 앱에 존재. "가설 B: 모델 크기가 다름" 반증됨.

---

## Phase 7: Compute Pre-Pass 도입 (2026-04-21)

### 가설

Vertex shader에서 같은 splat의 4개 vertex가 동일한 heavy 연산(covariance 3x3 행렬곱 3회 + eigendecomposition)을 4번 중복 수행. 1.18M × 4 × 2 eyes = 9.4M vertex invocations.

Compute shader pre-pass로 per-splat 연산을 1회만 수행하고, vertex shader는 precomputed 결과를 읽어 quad expansion만 수행하면 vertex ALU 75% 절감 (보수적 추정 30-50%).

### 구현

| 파일 | 변경 |
|------|------|
| `ShaderCommon.h` | `PrecomputedSplat` 구조체 (32B), `BufferIndexPrecomputed = 3` 추가 |
| `SplatPreprocess.metal` | **신규** — compute kernel: frustum cull → SH color → covariance 2D → eigendecomposition |
| `SingleStageRenderPath.metal` | `singleStagePrecomputedVertexShader` 추가: precomputed 읽기 + quad expansion only |
| `MultiStageRenderPath.metal` | `multiStagePrecomputedVertexShader` 추가: 동일 |
| `SplatRenderer.swift` | compute pipeline 생성, precomputed 버퍼 ring buffer (3개), eye별 2회 dispatch, render에서 precomputed vertex shader 사용 |

**PrecomputedSplat 구조체** (32B/splat):
```metal
struct PrecomputedSplat {
    float4 projectedCenter;   // 16B — NDC 좌표 (w=0이면 culled)
    half2  axis1;             //  4B — screen-space eigenvector 1
    half2  axis2;             //  4B — screen-space eigenvector 2
    half4  color;             //  8B — linear color + alpha
};
```

**Stereo 처리**: eye별 2회 compute dispatch (view-dependent 연산이 대부분이므로 공유 불가)

**메모리**: 1.18M × 2 eyes × 32B × 3 ring buffers = ~226MB

**렌더링 파이프라인**:
```
[이전]
  Vertex Shader (9.4M invocations): heavy per-splat math + quad expansion

[이후]
  Compute Pre-Pass (2.36M dispatches): heavy per-splat math (1회씩만)
  → Memory Barrier →
  Vertex Shader (9.4M invocations): buffer read + quad expansion (trivial)
```

### 테스트 결과

| Visible Splats | Culled % | FPS | 비고 |
|---|---|---|---|
| ~158K | 86% | **90 FPS** | GPU frustum culling 효과 |
| ~650K | 44% | **91 FPS** | 매우 좋음 |
| ~900K-980K | 17-25% | **45 FPS** | 1단계 하락 |
| ~1.18M (전체) | 0% | **22-30 FPS** | **변경 전과 동일** |

### 결론

- **GPU frustum culling**: compute pre-pass에서 frustum 밖 splat을 w=0으로 마킹 → vertex shader에서 degenerate quad 생성 → 부분 시야에서 큰 효과
- **정면 전체 시야**: **FPS 변화 없음** (22-30 FPS 그대로)
- **Vertex ALU 중복은 병목이 아니었음**: Apple GPU가 같은 splat의 4개 vertex에 대해 내부적으로 이미 최적화 (vertex caching / warp-level 공유)
- **실제 병목**: fragment/blending, memory bandwidth, 또는 draw call 구조 — Instruments 프로파일링 필요

### 버그 수정: Ring Buffer 추가

**증상**: 모델이 심하게 깜빡거림 (테스트 중 보고)

**원인**: Precomputed 버퍼가 1개뿐인데, 최대 3프레임이 동시 in-flight. 프레임 N+1의 compute가 프레임 N의 vertex shader가 아직 읽고 있는 버퍼를 덮어씀.

**수정**: Uniform 버퍼와 같은 ring buffer 방식으로 3개 precomputed 버퍼 할당, `uniformBufferIndex`와 동일 인덱스 사용.

### 현재 상태 (Phase 7 완료 후)

**적용된 최적화**:
1. C++ std::sort + nth_element (SortBridge)
2. UInt64 packed keys (캐시 효율)
3. CPU frustum culling (sort 단계)
4. GPU frustum culling (compute pre-pass)
5. Compute pre-pass (per-splat 연산 1회)
6. Precomputed vertex shader (trivial quad expansion)
7. highQualityDepth = true (alpha-weighted depth)
8. maxRenderCount = .max (capping 비활성화)
9. Spatial Events API (HandTrackingProvider 제거)

**미해결**:
- 정면 전체 시야(1.18M, 0% culled)에서 22-30 FPS → 떨림
- App Store 앱은 동일 조건에서 안정적 — 비공개 최적화 존재
- **Instruments Metal System Trace 결과 → Phase 8 참조**

---

## Phase 8: Instruments Metal System Trace 분석 (2026-04-21)

### 측정 환경

- **디바이스**: Apple Vision Pro (M2)
- **상태**: Compute pre-pass 적용된 상태 (Phase 7)
- **PLY**: 1.18M splats, maxRenderCount = .max (전체 렌더)
- **측정 시간**: ~1분 45초
- **Thermal State**: Nominal (스로틀링 없음)

### GPU 시간 분석 (SharpMemory 프로세스)

| Stage | Total | 비율 | Max Duration (프레임) | Avg CPU→GPU Latency |
|-------|-------|------|---------------------|---------------------|
| **Vertex** | 1.13 min | **49%** | 25.37 ms | 20.76 ms |
| **Fragment** | 55.93 s | **40%** | 15.74 ms (worst: 46.10 ms) | — |
| **Compute** | 15.23 s | **11%** | 18.70 ms | 14.42 ms |

전체 Metal Encoder: 10,413개, Total 259.85ms, Max 567.83μs

### 핵심 발견

1. **Vertex가 49%로 최대 병목**: compute pre-pass가 vertex를 가볍게 만들어야 했으나, 9.4M vertex invocations × 38MB precomputed 버퍼 읽기가 대역폭 병목. Max 25.37ms는 45 FPS(22ms) 예산을 단독 초과.

2. **Fragment도 40%로 매우 큼**: 1.18M splats의 alpha blending 비용. Vertex를 완전히 제거해도 Fragment max 15.74ms → 45 FPS 겨우 달성. **단일 병목이 아닌 vertex + fragment 복합 병목**.

3. **Compute 11%는 순수 오버헤드**: 원래 없던 compute pre-pass가 추가한 비용. FPS 개선 없이 GPU 시간만 증가.

4. **한 프레임 최악 시나리오**: Vertex 25ms + Fragment 46ms + Compute 18ms. Apple TBDR로 일부 겹치더라도 45 FPS 예산 크게 초과.

### 결론

- **Compute pre-pass 되돌리기 결정**: 11% 오버헤드만 추가하고 vertex 절감 효과 없음
- **vertex + fragment 복합 병목**: 어느 한쪽만 최적화해서는 45 FPS 안정 달성 불가
- App Store 앱이 같은 1.18M splats를 안정적으로 렌더링하는 비결은 여전히 불명

---

## Reference: SplatRenderer Parameters

```swift
public func render(
    viewports: [ViewportDescriptor],
    colorTexture: MTLTexture,
    colorStoreAction: MTLStoreAction,
    depthTexture: MTLTexture?,
    rasterizationRateMap: MTLRasterizationRateMap?,
    renderTargetArrayLength: Int,
    accessTimeout: TimeInterval = 0.1,  // render 접근 대기
    sortTimeout: TimeInterval = 0.1,    // sort 완료 대기
    to commandBuffer: MTLCommandBuffer
) throws -> Bool

public init(
    device: MTLDevice,
    colorFormat: MTLPixelFormat,
    depthFormat: MTLPixelFormat,
    sampleCount: Int = 1,
    maxViewCount: Int = 1,
    maxSimultaneousRenders: Int = 1,
    highQualityDepth: Bool = true,
    writeDepth: Bool = true
)
```
