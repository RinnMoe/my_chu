import {
  DesktopWidgetSnapshot,
  parseDesktopWidgetSnapshot,
  SCHEDULE_TARGET_ID,
  SETTINGS_WEEK_TARGET_ID,
} from './DesktopWidgetSnapshotStore';
import { openDesktopWidgetTarget } from './DesktopWidgetCardActions';
import { courseBgResource, courseFgResource } from './DesktopWidgetCardPalette';
import {
  formatWeekCellText,
  projectWidgetWeek,
  weekDateAt,
  WeekCourseSlot,
  WeekScheduleData,
} from './WeekScheduleWidgetData';

@Entry
@Component
struct WeekScheduleWidgetCard {
  @LocalStorageProp('snapshot') @Watch('recompute') private snapshotText: string = '';
  @LocalStorageProp('snapshotAvailable') @Watch('recompute') private snapshotAvailable: boolean = false;
  @LocalStorageProp('renderedAt') @Watch('recompute') private renderedAt: number = Date.now();

  @State private projected: WeekScheduleData = projectWidgetWeek(null, Date.now());

  aboutToAppear(): void {
    this.recompute();
  }

  private recompute(): void {
    const now = Date.now();
    const parsed: DesktopWidgetSnapshot | null = this.snapshotAvailable
      ? parseDesktopWidgetSnapshot(this.snapshotText)
      : null;
    this.projected = projectWidgetWeek(parsed, now);
  }

  private shortDate(dateStr: string): string {
    const d = new Date(`${dateStr}T00:00:00Z`);
    return `${d.getUTCMonth() + 1}.${d.getUTCDate()}`;
  }

  private headerTitle(): string {
    if (this.projected.currentWeek !== null) {
      return `第${this.projected.currentWeek}周`;
    }
    if (this.projected.termPhase.kind === 'beforeTerm') {
      return `${this.projected.termPhase.value}天后开学`;
    }
    if (this.projected.termPhase.kind === 'afterTerm') return '已结课';
    return '周课表';
  }

  private emptyMessage(): string {
    const status = this.projected.status;
    if (status === 'signedOut') return '未登录';
    if (status === 'noSchedule') return '尚未导入课表';
    if (status === 'calendarUnavailable') return '学期尚未同步';
    if (status === 'outsideTerm') {
      if (this.projected.termPhase.kind === 'beforeTerm') {
        return `距离开学还有 ${this.projected.termPhase.value} 天`;
      }
      if (this.projected.termPhase.kind === 'afterTerm') return '学期已经结束啦';
      return '当前不在教学周';
    }
    if (status === 'ready') return '本周没有课哦';
    return '打开应用同步课表';
  }

  private emptyCta(): string {
    const status = this.projected.status;
    if (status === 'signedOut') return '去登录';
    if (status === 'noSchedule') return '去导入';
    if (status === 'calendarUnavailable') return '打开课表';
    if (status === 'unavailable') return '去同步';
    return '';
  }

  private hasCourses(): boolean {
    return this.dayIndices().some((day: number) =>
      this.projected.days[day]?.some((slot: WeekCourseSlot) => slot.courses.length > 0) ?? false);
  }

  private dayIndices(): Array<number> {
    return this.projected.showWeekend ? [0, 1, 2, 3, 4, 5, 6] : [0, 1, 2, 3, 4];
  }

  private slotWeight(slot: WeekCourseSlot): number {
    let weight = slot.endPeriod - slot.startPeriod + 1;
    if (slot.startPeriod <= 4 && slot.endPeriod > 4) weight += 0.15;
    if (slot.startPeriod <= 8 && slot.endPeriod > 8) weight += 0.15;
    return weight;
  }

  private monthLabel(): string {
    const d = new Date(`${this.projected.weekStart}T00:00:00Z`);
    return `${d.getUTCMonth() + 1}月`;
  }

  private headerDateLabel(day: number): string {
    const d = new Date(`${weekDateAt(this.projected.weekStart, day)}T00:00:00Z`);
    return `${d.getUTCMonth() + 1}/${d.getUTCDate()}`;
  }

  private periodStartTime(period: number): string {
    const found = this.projected.periodTimes.find((item) => item.period === period);
    return found !== undefined ? found.startTime : '';
  }

  private periodEndTime(period: number): string {
    const found = this.projected.periodTimes.find((item) => item.period === period);
    return found !== undefined ? found.endTime : '';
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
      // Single-line compact header
      Row() {
        Text(this.headerTitle())
          .fontSize(14)
          .fontWeight(700)
          .fontColor($r('app.color.widget_on_surface'))
          .maxLines(1)
        Text(`${this.shortDate(this.projected.weekStart)}–${this.shortDate(weekDateAt(this.projected.weekStart, 6))}`)
          .layoutWeight(1)
          .fontSize(11)
          .fontColor($r('app.color.widget_on_surface_variant'))
          .margin({ left: 8 })
          .maxLines(1)
        Image($r('app.media.ic_widget_settings'))
          .width(16)
          .height(16)
          .fillColor($r('app.color.widget_on_surface_variant'))
          .padding(2)
          .margin({ left: 4 })
          .onClick(() => openDesktopWidgetTarget(this, SETTINGS_WEEK_TARGET_ID))
      }
      .width('100%')
      .margin({ bottom: 6 })

      if (this.projected.status !== 'ready' || !this.hasCourses()) {
        Column() {
          Text(this.emptyMessage())
            .fontSize(14)
            .fontWeight(500)
            .fontColor($r('app.color.widget_on_surface'))
            .textAlign(TextAlign.Center)
            .maxLines(2)
          if (this.emptyCta().length > 0) {
            Text(this.emptyCta())
              .fontSize(10)
              .fontWeight(500)
              .fontColor($r('app.color.widget_on_primary_container'))
              .backgroundColor($r('app.color.widget_primary_container'))
              .borderRadius(12)
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .margin({ top: 8 })
          }
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else {
        // Two-line fixed weekday header
        Row() {
          Text(this.monthLabel())
            .width(34)
            .fontSize(10)
            .fontWeight(600)
            .fontColor($r('app.color.widget_on_surface_variant'))
            .textAlign(TextAlign.Center)
          ForEach(this.dayIndices(), (day: number) => {
            Column() {
              Text(['一', '二', '三', '四', '五', '六', '日'][day])
                .fontSize(9)
                .fontWeight(weekDateAt(this.projected.weekStart, day) === this.projected.today ? 700 : 400)
                .fontColor(weekDateAt(this.projected.weekStart, day) === this.projected.today
                  ? $r('app.color.widget_primary')
                  : $r('app.color.widget_on_surface_variant'))
              Text(this.headerDateLabel(day))
                .fontSize(9)
                .fontWeight(weekDateAt(this.projected.weekStart, day) === this.projected.today ? 700 : 400)
                .fontColor(weekDateAt(this.projected.weekStart, day) === this.projected.today
                  ? $r('app.color.widget_on_primary')
                  : $r('app.color.widget_on_surface_variant'))
                .backgroundColor(weekDateAt(this.projected.weekStart, day) === this.projected.today
                  ? $r('app.color.widget_primary')
                  : Color.Transparent)
                .borderRadius(6)
                .padding({ left: 4, right: 4, top: 1, bottom: 1 })
                .margin({ top: 1 })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Center)
          })
        }
        .width('100%')
        .height(28)
        .margin({ bottom: 4 })

        // Scrollable 11-period grid body
        Scroll() {
          Row() {
            Column() {
              ForEach([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11], (period: number) => {
                Column() {
                  Text(`${period}`)
                    .fontSize(9.5)
                    .fontWeight(600)
                    .fontColor($r('app.color.widget_on_surface'))
                  if (this.periodStartTime(period).length > 0) {
                    Text(this.periodStartTime(period))
                      .fontSize(7.5)
                      .fontColor($r('app.color.widget_on_surface_variant'))
                    Text(this.periodEndTime(period))
                      .fontSize(7.5)
                      .fontColor($r('app.color.widget_on_surface_variant'))
                  }
                }
                .width('100%')
                .layoutWeight(1)
                .justifyContent(FlexAlign.Center)
                .alignItems(HorizontalAlign.Center)
                if (period === 4 || period === 8) {
                  Blank().layoutWeight(0.15)
                }
              })
            }
            .width(34)
            .height('100%')

            ForEach(this.dayIndices(), (day: number) => {
              Column() {
                ForEach(this.projected.days[day], (slot: WeekCourseSlot) => {
                  if (slot.courses.length === 0) {
                    Blank().layoutWeight(this.slotWeight(slot))
                  } else {
                    Column() {
                      if (slot.courses.length > 1) {
                        Text(`${slot.courses.length}门冲突`)
                          .width('100%')
                          .fontSize(7.5)
                          .fontWeight(600)
                          .fontColor(courseFgResource(this.projected.style.palette, slot.courses[0].courseName))
                          .textAlign(TextAlign.Center)
                          .maxLines(1)
                      }
                      Column() {
                        Text(formatWeekCellText(slot.courses[0].courseName, 6, 2))
                          .width('100%')
                          .fontSize(this.projected.showWeekend ? 9 : 10)
                          .fontWeight(600)
                          .fontColor(courseFgResource(this.projected.style.palette, slot.courses[0].courseName))
                          .textAlign(TextAlign.Center)
                          .maxLines(2)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                      }
                      .width('100%')
                      .layoutWeight(1)
                      .justifyContent(FlexAlign.Center)
                      .alignItems(HorizontalAlign.Center)
                      if (slot.courses[0].location.length > 0) {
                        Text(formatWeekCellText(slot.courses[0].location, 6, 2))
                          .width('100%')
                          .fontSize(this.projected.showWeekend ? 7.5 : 8.5)
                          .fontColor(courseFgResource(this.projected.style.palette, slot.courses[0].courseName))
                          .textAlign(TextAlign.Center)
                          .maxLines(2)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                      }
                    }
                    .width('100%')
                    .layoutWeight(this.slotWeight(slot))
                    .padding({ left: 2, right: 2, top: 3, bottom: 3 })
                    .margin({ top: 1, bottom: 1 })
                    .backgroundColor(courseBgResource(this.projected.style.palette, slot.courses[0].courseName))
                    .opacity(this.projected.style.backgroundOpacity < 0.99 ? 0.9 : 1)
                    .borderRadius(6)
                    .clip(true)
                    .justifyContent(FlexAlign.Start)
                    .alignItems(HorizontalAlign.Center)
                  }
                  if (slot.endPeriod === 4 || slot.endPeriod === 8) {
                    Blank().layoutWeight(0.15)
                  }
                }, (slot: WeekCourseSlot) => `${day}-${slot.startPeriod}`)
              }
              .layoutWeight(1)
              .height('100%')
              .padding({ left: 1.5, right: 1.5 })
            })
          }
          .width('100%')
          .height(596)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }
      }
      .width('100%')
      .height('100%')
      .padding(12)
    }
    .width('100%')
    .height('100%')
    .borderRadius(20)
    .clip(true)
    .onClick(() => openDesktopWidgetTarget(this, SCHEDULE_TARGET_ID))
  }
}
