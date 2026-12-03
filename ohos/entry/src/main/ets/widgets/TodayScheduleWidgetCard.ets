import {
  DesktopWidgetOccurrence,
  DesktopWidgetSnapshot,
  parseDesktopWidgetSnapshot,
  SCHEDULE_TARGET_ID,
  SETTINGS_TODAY_TARGET_ID,
} from './DesktopWidgetSnapshotStore';
import {
  formatTomorrowPreview,
  isCourseOngoing,
  projectWidgetToday,
  TodayScheduleWidgetData,
} from './TodayScheduleWidgetData';
import { courseAccentResource } from './DesktopWidgetCardPalette';
import { openDesktopWidgetTarget } from './DesktopWidgetCardActions';

@Entry
@Component
struct TodayScheduleWidgetCard {
  @LocalStorageProp('snapshot') @Watch('recompute') private snapshotText: string = '';
  @LocalStorageProp('snapshotAvailable') @Watch('recompute') private snapshotAvailable: boolean = false;
  @LocalStorageProp('renderedAt') @Watch('recompute') private renderedAt: number = Date.now();
  @LocalStorageProp('formDimension') private formDimension: number = 2;

  @State private projected: TodayScheduleWidgetData = projectWidgetToday(null, Date.now());

  aboutToAppear(): void {
    this.recompute();
  }

  private recompute(): void {
    const now = Date.now();
    const parsed: DesktopWidgetSnapshot | null = this.snapshotAvailable
      ? parseDesktopWidgetSnapshot(this.snapshotText)
      : null;
    this.projected = projectWidgetToday(parsed, now);
  }

  private showingTomorrow(): boolean {
    return this.projected.status === 'ready' &&
      this.projected.allEndedToday &&
      this.projected.style.showTomorrowWhenDone &&
      this.projected.tomorrowCourses.length > 0;
  }

  private activeCourses(): Array<DesktopWidgetOccurrence> {
    return this.showingTomorrow() ? this.projected.tomorrowCourses : this.projected.courses;
  }

  private displayDateLabel(): string {
    const dateStr = this.showingTomorrow() ? this.projected.tomorrowDate : this.projected.businessDate;
    const parsed = new Date(`${dateStr}T00:00:00Z`);
    const weekday = ['日', '一', '二', '三', '四', '五', '六'][parsed.getUTCDay()];
    const month = parsed.getUTCMonth() + 1;
    const day = parsed.getUTCDate();
    if (this.formDimension === 2) {
      return this.showingTomorrow() ? `明 ${month}.${day}` : `${month}.${day} 周${weekday}`;
    }
    return `${month}.${day} 周${weekday}`;
  }

  private compactEmptyMessage(): string {
    if (this.showingTomorrow()) return '明天没有课哦';
    if (this.projected.allEndedToday) return '今天上完啦';
    if (this.projected.termPhase.kind === 'beforeTerm') {
      return `距离开学还有 ${this.projected.termPhase.value} 天`;
    }
    if (this.projected.termPhase.kind === 'afterTerm') return '学期已经结束啦';
    return '今天没有课啦';
  }

  private tomorrowPreviewHint(): string {
    if (this.showingTomorrow() || this.projected.tomorrowCourses.length === 0) return '';
    return formatTomorrowPreview(this.projected.tomorrowCourses[0]);
  }

  private unavailableCopy(): Array<string> {
    const status = this.projected.status;
    if (status === 'signedOut') return ['未登录', '去登录'];
    if (status === 'noSchedule') return ['尚未导入课表', '去导入'];
    if (status === 'calendarUnavailable') return ['学期尚未同步', '打开课表'];
    return ['打开应用同步课表', '去同步'];
  }

  private detailText(course: DesktopWidgetOccurrence): string {
    const parts: Array<string> = [];
    if (course.location.length > 0) parts.push(course.location);
    if (course.periodLabel.length > 0) parts.push(course.periodLabel);
    return parts.length > 0 ? parts.join(' · ') : '待定';
  }

  private courseOngoing(course: DesktopWidgetOccurrence): boolean {
    return !this.showingTomorrow() && isCourseOngoing(course, Date.now());
  }

  build() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.widget_surface'))
        .opacity(this.projected.style.backgroundOpacity)
        .borderRadius(20)

      Column() {
      // Header
      Row() {
        Row() {
          Text(this.displayDateLabel())
            .fontSize(this.formDimension === 2 ? 12.5 : 14)
            .fontWeight(700)
            .fontColor(this.formDimension === 2 && this.showingTomorrow()
              ? $r('app.color.widget_primary')
              : $r('app.color.widget_on_surface'))
            .maxLines(1)
          if (this.formDimension !== 2) {
            if (this.showingTomorrow()) {
              Text('今天上完啦 · 明天')
                .fontSize(11)
                .fontColor($r('app.color.widget_primary'))
                .margin({ left: 6 })
                .maxLines(1)
            } else if (this.projected.termPhase.kind === 'inTerm') {
              Text(`第${this.projected.termPhase.value}周`)
                .fontSize(11)
                .fontColor($r('app.color.widget_on_surface_variant'))
                .margin({ left: 6 })
                .maxLines(1)
            } else if (this.projected.termPhase.kind === 'beforeTerm') {
              Text(`${this.projected.termPhase.value}天后开学`)
                .fontSize(11)
                .fontColor($r('app.color.widget_on_surface_variant'))
                .margin({ left: 6 })
                .maxLines(1)
            } else if (this.projected.termPhase.kind === 'afterTerm') {
              Text('已结课')
                .fontSize(11)
                .fontColor($r('app.color.widget_on_surface_variant'))
                .margin({ left: 6 })
                .maxLines(1)
            }
          }
          if (!this.showingTomorrow() && this.projected.sourceLabel.length > 0) {
            Text(this.projected.sourceLabel)
              .fontSize(this.formDimension === 2 ? 9.5 : 10)
              .fontColor($r('app.color.widget_on_surface_variant'))
              .margin({ left: this.formDimension === 2 ? 4 : 6 })
              .maxLines(1)
          }
        }
        .layoutWeight(1)

        if (this.formDimension !== 2 && this.projected.status === 'ready' && this.activeCourses().length > 0) {
          Text(this.showingTomorrow()
            ? `共${this.activeCourses().length}门`
            : `剩${this.activeCourses().length}门`)
            .fontSize(11)
            .fontColor($r('app.color.widget_on_surface_variant'))
            .maxLines(1)
        }
        Image($r('app.media.ic_widget_settings'))
          .width(this.formDimension === 2 ? 14 : 16)
          .height(this.formDimension === 2 ? 14 : 16)
          .fillColor($r('app.color.widget_on_surface_variant'))
          .padding(2)
          .margin({ left: 4 })
          .onClick(() => openDesktopWidgetTarget(this, SETTINGS_TODAY_TARGET_ID))
      }
      .width('100%')
      .margin({ bottom: this.formDimension === 2 ? 8 : 9 })

      // Body
      if (this.projected.status !== 'ready') {
        Column() {
          Text(this.unavailableCopy()[0])
            .fontSize(this.formDimension === 2 ? 12.5 : 14)
            .fontWeight(500)
            .fontColor($r('app.color.widget_on_surface'))
            .textAlign(TextAlign.Center)
            .maxLines(2)
          Text(this.unavailableCopy()[1])
            .fontSize(10)
            .fontWeight(500)
            .fontColor($r('app.color.widget_on_primary_container'))
            .backgroundColor($r('app.color.widget_primary_container'))
            .borderRadius(12)
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .margin({ top: 8 })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else if (this.activeCourses().length === 0) {
        Column() {
          Text(this.compactEmptyMessage())
            .fontSize(this.formDimension === 2 ? 12.5 : 14)
            .fontWeight(500)
            .fontColor($r('app.color.widget_on_surface'))
            .textAlign(TextAlign.Center)
            .maxLines(2)
          if (this.tomorrowPreviewHint().length > 0) {
            Text(this.tomorrowPreviewHint())
              .fontSize(this.formDimension === 2 ? 10 : 11)
              .fontColor($r('app.color.widget_on_surface_variant'))
              .textAlign(TextAlign.Center)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 4 })
          }
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else if (this.formDimension === 2) {
        // 2x2: Focus first course + compact next-course preview line
        Column() {
          Column() {
            Row() {
              Column()
                .width(3)
                .height(12)
                .backgroundColor(courseAccentResource(this.projected.style.palette, this.activeCourses()[0].courseName))
                .borderRadius(2)
              Text(this.courseOngoing(this.activeCourses()[0])
                ? '上课中'
                : (this.activeCourses()[0].startTime !== null && this.activeCourses()[0].endTime !== null
                  ? `${this.activeCourses()[0].startTime}–${this.activeCourses()[0].endTime}`
                  : this.activeCourses()[0].periodLabel))
                .fontSize(10)
                .fontWeight(500)
                .fontColor(this.courseOngoing(this.activeCourses()[0])
                  ? $r('app.color.widget_primary')
                  : $r('app.color.widget_on_surface_variant'))
                .margin({ left: 5 })
                .maxLines(1)
            }
            .width('100%')

            Text(this.activeCourses()[0].courseName)
              .fontSize(13)
              .fontWeight(700)
              .fontColor(this.courseOngoing(this.activeCourses()[0])
                ? $r('app.color.widget_on_primary_container')
                : $r('app.color.widget_on_surface'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 4 })

            if (this.activeCourses()[0].location.length > 0) {
              Text(this.activeCourses()[0].location)
                .fontSize(10.5)
                .fontColor($r('app.color.widget_on_surface_variant'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ top: 2 })
            }
          }
          .width('100%')
          .layoutWeight(1)
          .backgroundColor(this.courseOngoing(this.activeCourses()[0])
            ? $r('app.color.widget_primary_container')
            : $r('app.color.widget_card'))
          .borderRadius(12)
          .padding({ left: 9, right: 9, top: 7, bottom: 7 })
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Start)

          if (this.activeCourses().length > 1) {
            Row() {
              Column()
                .width(6)
                .height(6)
                .backgroundColor(courseAccentResource(this.projected.style.palette, this.activeCourses()[1].courseName))
                .borderRadius(3)
              Text(this.activeCourses()[1].startTime ?? this.activeCourses()[1].periodLabel)
                .fontSize(10)
                .fontColor($r('app.color.widget_on_surface_variant'))
                .margin({ left: 5 })
                .maxLines(1)
              Text(this.activeCourses()[1].courseName)
                .layoutWeight(1)
                .fontSize(10.5)
                .fontColor($r('app.color.widget_on_surface'))
                .margin({ left: 4 })
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              if (this.activeCourses().length > 2) {
                Text(`+${this.activeCourses().length - 2}`)
                  .fontSize(10)
                  .fontWeight(700)
                  .fontColor($r('app.color.widget_primary'))
                  .maxLines(1)
              }
            }
            .width('100%')
            .margin({ top: 6 })
            .alignItems(VerticalAlign.Center)
          }
        }
        .width('100%')
        .layoutWeight(1)
      } else {
        // 2x4 wide card: up to 2 rows + explicit overflow indicator
        Column() {
          ForEach(
            this.activeCourses().slice(0, 2),
            (course: DesktopWidgetOccurrence) => {
              Row() {
                Column()
                  .width(3.5)
                  .height(30)
                  .backgroundColor(courseAccentResource(this.projected.style.palette, course.courseName))
                  .borderRadius(2)
                Column() {
                  Row() {
                    Text(course.courseName)
                      .layoutWeight(1)
                      .fontSize(13)
                      .fontWeight(700)
                      .fontColor(this.courseOngoing(course)
                        ? $r('app.color.widget_on_primary_container')
                        : $r('app.color.widget_on_surface'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    if (this.courseOngoing(course)) {
                      Text('上课中')
                        .fontSize(10)
                        .fontWeight(700)
                        .fontColor($r('app.color.widget_primary'))
                        .margin({ left: 4 })
                    }
                  }
                  .width('100%')
                  Text(this.detailText(course))
                    .fontSize(10.5)
                    .fontColor(this.courseOngoing(course)
                      ? $r('app.color.widget_primary')
                      : $r('app.color.widget_on_surface_variant'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .margin({ top: 2 })
                }
                .layoutWeight(1)
                .margin({ left: 9, right: 6 })
                .alignItems(HorizontalAlign.Start)

                if (course.startTime !== null && course.endTime !== null) {
                  Column() {
                    Text(course.startTime)
                      .fontSize(11.5)
                      .fontWeight(500)
                      .fontColor(this.courseOngoing(course)
                        ? $r('app.color.widget_on_primary_container')
                        : $r('app.color.widget_on_surface'))
                    Text(course.endTime)
                      .fontSize(10)
                      .fontColor(this.courseOngoing(course)
                        ? $r('app.color.widget_primary')
                        : $r('app.color.widget_on_surface_variant'))
                  }
                  .alignItems(HorizontalAlign.End)
                } else {
                  Text(course.periodLabel)
                    .fontSize(10.5)
                    .fontColor($r('app.color.widget_on_surface_variant'))
                }
              }
              .width('100%')
              .backgroundColor(this.courseOngoing(course)
                ? $r('app.color.widget_primary_container')
                : $r('app.color.widget_card'))
              .borderRadius(12)
              .padding({ left: 10, right: 10, top: 7, bottom: 7 })
              .margin({ bottom: 5 })
            },
            (course: DesktopWidgetOccurrence) => course.id,
          )
          if (this.activeCourses().length > 2) {
            Text(`还有 ${this.activeCourses().length - 2} 门`)
              .fontSize(10)
              .fontColor($r('app.color.widget_on_surface_variant'))
              .width('100%')
              .textAlign(TextAlign.Center)
          }
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .height('100%')
    .padding(this.formDimension === 2 ? 12 : 14)
    }
    .width('100%')
    .height('100%')
    .borderRadius(20)
    .clip(true)
    .onClick(() => openDesktopWidgetTarget(this, SCHEDULE_TARGET_ID))
  }
}
