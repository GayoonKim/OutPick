# 브랜드 운영과 관리자 기능 이관 검증

[공통 검사](README.md)를 먼저 확인한다. 이 문서의 설정 파일은 `verification/` 아래에 있다. 검사별 명령, 실행 대상과 필수 ID는 해당 JSON에 있다. 실제 SDK, 격리된 테스트, 화면 조작과 이미지 검증의 결과는 각각의 근거로 판정한다. 판독에 쓰는 입력의 원본과 실행 회차를 대조한다.

## 관리자 기능 이관과 공개 흐름

- 관리자 기능 제거는 [소스 검사](ios-admin-full-retirement-source.json), [UI 검사](ios-admin-full-retirement-ui.json)와 [시즌 이관](admin-season-retirement.json)으로 확인한다. 종료된 검사와 이유는 [이관표](ios-migration-map.json)의 `retirements`, 이관 당시 범위는 [PR #40](https://github.com/GayoonKim/OutPick/pull/40)에서 확인한다.
- 공개 계약 준비는 [준비 검사](brand-operations-preparation.json), 공개 요청과 조회는 [브랜드 검사](brand-operations.json)를 사용한다. 요청 내역을 떠난 뒤 늦은 응답이 화면 이동이나 오류를 일으키는지 확인한다. 공개 계약 준비에는 [무결성](repository-integrity.json)과 [민감정보](secrets.json) 검사도 함께 실행한다. 실제 Firestore 규칙, 인덱스와 서버 연동은 별도 근거가 필요하다.
- 문구, 정렬과 날짜 표시를 확인할 때는 [UI 검사](brand-operations-ui.json)를 사용한다. 호출이나 데이터, 공개 범위가 바뀌면 해당 기능의 필수 검사 범위를 다시 확인한다.

## Development 앱과 실제 SDK

- [일반 사용자 준비 검사](development-consumer-preparation.json)는 `OUTPICK_BRAND_LOCAL_UI=0`으로 실행한다. 격리된 준비 결과와 실제 SDK 결과를 구분한다.
- [Development 빌드](brand-request-normal-device-build.json)는 일반 iOS 대상으로 서명한다. [빌드 산출물 검사](brand-request-normal-device-artifact.json)에만 `OUTPICK_QA_DEVICE_UDID`를 전달해 기존 프로파일에 해당 기기가 포함됐는지 확인한다. 기기 식별자와 프로파일 내용은 출력하지 않는다.
- [접수 증거 검사](development-brand-request-sdk.json)는 `OUTPICK_BRAND_DEVELOPMENT_EVIDENCE`와 `OUTPICK_BRAND_DEVELOPMENT_PROVENANCE`로 원본, 단일 접수, 엄격한 응답 변환, 동일 요청의 내역과 커서를 확인한다. 실패를 재현하려고 실제 요청을 추가로 보내지 않는다.
- [내역 후속 조회](development-brand-history-followup.json)는 `OUTPICK_BRAND_HISTORY_ACCEPTANCE`와 새 기기 증거로 설치 지문, 같은 요청과 그룹, 양쪽 범위와 커서를 대조한다. 기존 접수는 다시 실행하지 않는다.
- [접수 후 화면 이동](brand-request-submit-navigation.json)은 성공, 상태별 내역, 실패 시 입력 보존, 재시도와 화면 이탈 뒤 응답을 확인한다. 화면과 이미지 품질은 별도로 확인한다.
- [관심 스타일 재확인](development-interest-recheck.json)은 `OUTPICK_INTEREST_QA_OUTPUT`과 `OUTPICK_INTEREST_QA_OBSERVATION`에 기기 관찰 근거를 전달한다. 원시 콘솔과 인증정보는 저장하지 않는다. 관찰 결과만으로 과거 오류의 원인을 확정하지 않는다.
- [게시 결과 검사](development-brand-publication.json)는 `OUTPICK_BRAND_PUBLICATION_ACCEPTANCE`, 게시 후 재조회가 허용된 시점 이후 새로 수집한 내역과 수집 근거, `OUTPICK_IMAGE_QA_OUTPUT`을 사용한다. 이전 접수 자료는 동일 요청과 설치 지문을 대조할 때 쓴다. 승인된 동일 앱에서 [이미지 계측](../tools/development-consumer/capture-image-metrics.mjs)으로 허용된 이벤트를 수집하고 고정된 사본을 판정한다. 원격 게시나 접수를 다시 하지 않는다. 화면과 원본 이미지에 대한 별도 확인이 필요하다.

후속 조회와 게시 검증을 실행할 때마다 `OUTPICK_BRAND_DEVELOPMENT_EVIDENCE`와 `OUTPICK_BRAND_DEVELOPMENT_PROVENANCE`를 해당 단계에서 새로 수집한 원본과 수집 근거 경로로 갱신한다.

## 로컬 서버와 게시 후 조회

서버와 중계의 시작, 초기화와 종료는 Backend가 담당한다. 대상 회차와 리스너, 게시 상태를 확인한 뒤 실행한다. `OUTPICK_BRAND_LOCAL_TARGET`, `OUTPICK_BRAND_LOCAL_LOGIN`과 필요한 입력은 실행 시 전달한다. 로그인 파일은 권한 600으로 제한하고 비밀번호와 토큰을 로그, 명령 인자나 번들에 넣지 않는다.

- [로컬 소비자 회귀](brand-operations-local-consumer.json)와 [SDK 준비](brand-operations-local-sdk-preparation.json)에서 격리 빌드와 입력을 먼저 확인한다. `OUTPICK_BRAND_LOCAL_INTEGRATION`은 DEBUG 검증 조립에만 사용한다.
- [최초 접수](brand-operations-local-sdk.json) 후 웹 처리까지 기다린다. 처리 뒤에는 같은 회차의 [후속 조회](brand-operations-local-sdk-followup.json)만 실행한다. 최초 접수의 그룹 ID를 `OUTPICK_BRAND_LOCAL_GROUP`으로 전달한다.
- 게시 완료는 [게시 준비](brand-operations-publication-preparation.json)와 [게시 후 조회](brand-operations-local-sdk-published.json)로 확인한다. `OUTPICK_BRAND_LOCAL_ROUND`, `OUTPICK_BRAND_LOCAL_GROUP`, `OUTPICK_BRAND_LOCAL_BRAND`, `OUTPICK_BRAND_LOCAL_PUBLICATION_EVIDENCE`를 전달한다. 파일의 존재와 해시만으로 게시 성공을 판정하지 않는다. Backend 인계와 재조회 가능 시점을 확인한다.

## 화면과 실기기

- [UI 준비](brand-operations-local-ui-preparation.json) 후 [시뮬레이터 UI](brand-operations-local-ui.json)와 [원본 이미지 열기](brand-operations-local-post-detail.json)를 확인한다. `OUTPICK_BRAND_LOCAL_STORAGE_TARGET`과 `OUTPICK_BRAND_LOCAL_UI_BRAND_NAME`을 전달하면 실행기가 `OUTPICK_BRAND_LOCAL_OUTPUT`을 설정한다. 브랜드, 시즌, 상세 화면의 캡처와 실제 다운로드, 디코딩, Backend 원본의 크기와 해시를 대조한다.
- 내역 조회 실패는 [읽기 전용 진단 테스트](../OutPickTests/BrandLocalUIPreparationTests.swift)에서 확인한다. 호출명과 오류 도메인, 코드만 기록하고 원래 오류를 전달해야 한다. 요청과 오류에 포함된 민감정보는 기록하지 않는다.
- [기기 준비 검사](brand-operations-device-preparation.json)는 장치 선택과 환경 전달을 모의로 검사한다. 준비 도구가 고정한 회차, 허용 주소와 대상 해시가 현재 중계와 일치할 때만 진행한다. 실제 중계는 [기기 준비 도구](../tools/brand-operations/prepare-device.py)에 `--pointer <Backend의 현재 중계 정보>`와 `--output output/brand-operations-b5/device-l163`을 전달해 확인한다. 현재 회차와 네 서비스의 리스너, 허용 주소, 인증서 유효기간과 지문을 대조한다.
- 별도 승인한 임시 설정만 `--stage /private/tmp/outpick-device-…`로 준비해 설치된 앱의 `Library/Application Support/BrandLocalDevice`에 전달한다. 폴더는 700, 파일은 600으로 제한한다. `OUTPICK_DEBUG_INFOPLIST_FILE`은 검증 빌드에만 지정한다.
- [기기 빌드](brand-operations-local-device-build.json)는 일반 iOS 대상으로 서명을 확인한다. [기기 UI](brand-operations-local-device-ui.json)에만 `OUTPICK_BRAND_LOCAL_DEVICE_UDID`를 실행 시 전달한다. 기기에서 인증서 설치와 신뢰 설정을 마친 뒤 SDK를 사용한다. Mac에서 연결돼도 기기에서 신뢰가 거절될 수 있다. 인증서 검증을 끄거나 customDomain에서 useEmulator를 호출하지 않는다.
- 기기 UI 결과와 함께 네트워크 권한, 이미지 다운로드와 디코딩, Backend 원본의 SHA와 캡처 시각을 확인한다. 원격 프로파일 발급은 별도 승인 대상이다. 끝나면 Backend에 해당 중계의 종료를 요청한다.

## 이전 실행 기록

이전 실행 사례와 당시의 미검증 범위는 `git show 4dffab8f:verification/README.md`에서 확인한다. 해당 기록은 현재 입력의 통과 근거로 재사용하지 않는다.
