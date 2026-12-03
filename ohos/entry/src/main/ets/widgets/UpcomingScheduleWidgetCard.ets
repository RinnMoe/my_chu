import {
  DesktopWidgetOccurrence,
  DesktopWidgetSnapshot,
  parseDesktopWidgetSnapshot,
  SCHEDULE_TARGET_ID,
  SETTINGS_UPCOMING_TARGET_ID,
} from './DesktopWidgetSnapshotStore';
import {
  isCourseOngoing,
  projectWidgetUpcoming,
  UpcomingScheduleWidgetData,
} from './TodayScheduleWidgetData';
import { courseAccentResource } from './DesktopWidgetCardPalette';
import { openDesktopWidgetTarget } from './DesktopWidgetCardActions';

@Entry
@Component
struct UpcomingScheduleWidgetCard {
  @LocalStorageProp('snapshot') @Watch('recompute') private snapshotText: string = '';
  @LocalStorageProp('snapshotAvailable') @Watch('recompute') private snapshotAvailable: boolean = false;
  @LocalStorageProp('renderedAt') @Watch('recompute') private renderedAt: number = Date.now();

  @State private projected: UpcomingScheduleWidgetData = projectWidgetUpcoming(null, Date.now());

  aboutToAppear(): void {
    this.recompute();
  }

  private recompute(): void {
    const parsed: DesktopWidgetSnapshot | null = this.snapshotAvailable
      ? parseDesktopWidgetSnapshot(this.snapshotText)
      : null;
    this.projected = projectWidgetUpcoming(parsed, Date.now());
  }

  private shortDate(dateStr: string): string {
    const d = new Date(`${dateStr}T00:00:00Z`);
    return `${d.getUTCMonth() + 1}.${d.getUTCDate()}`;
  }

  private weekBadge(): string {
    if (this.projected.termPhase.kind === 'inTerm') return `第${this.projected.termPhase.value}周`;
    if (this.projected.termPhase.kind === 'beforeTerm') return `${this.projected.termPhase.value}天后开学`;
    if (this.projected.termPhase.kind === 'afterTerm') return '已结课';
    return '近日课程';
  }

  private todayEmptyText(): string {
    if (this.projected.allEndedToday) return '今天上完啦';
    if (this.projected.termPhase.kind === 'beforeTerm') {
      return `距离开学还有 ${this.projected.termPhase.value} 天`;
    }
    if (this.projected.termPhase.kind === 'afterTerm') return '学期已经结束啦';
    return '今天没有课啦';
  }

  private unavailableCopy(): Array<string> {
    const status = this.projected.todayStatus;
    if (status === 'signedOut') return ['未登录', '去登录'];
    if (status === 'noSchedule') return ['尚未导入课表', '去导入'];
    if (status === 'calendarUnavailable') return ['学期尚未同步', '打开课表'];
    return ['打开应用同步课表', '去同步'];
  }

  private subLabel(course: DesktopWidgetOccurrence): string {
    const time = course.startTime ?? course.periodLabel;
    if (time.length > 0 && course.location.length > 0) return `${time} ${course.location}`;
    return time.length > 0 ? time : course.location;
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
      Row() {
        Text(this.weekBadge())
          .fontSize(13.5)
          .fontWeight(700)
          .fontColor($r('app.color.widget_on_surface'))
        Text(`${this.shortDate(this.projected.businessDate)}–${this.shortDate(this.projected.tomorrowDate)}`)
          .layoutWeight(1)
          .fontSize(11)
          .fontColor($r('app.color.widget_on_surface_variant'))
          .margin({ left: 6 })
        if (this.projected.sourceLabel.length > 0) {
          Text(this.projected.sourceLabel)
            .fontSize(10)
            .fontColor($r('app.color.widget_on_surface_variant'))
        }
        Image($r('app.media.ic_widget_settings'))
          .width(16)
          .height(16)
          .fillColor($r('app.color.widget_on_surface_variant'))
          .padding(2)
          .margin({ left: 4 })
          .onClick(() => openDesktopWidgetTarget(this, SETTINGS_UPCOMING_TARGET_ID))
      }
      .width('100%')
      .margin({ bottom: 8 })

      if (this.projected.todayStatus !== 'ready' && this.projected.tomorrowStatus !== 'ready') {
        Column() {
          Text(this.unavailableCopy()[0])
            .fontSize(14)
            .fontWeight(500)
            .fontColor($r('app.color.widget_on_surface'))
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
      } else {
        Row() {
          // Today column
          Column() {
            Row() {
              Text('今天')
                .fontSize(11.5)
                .fontWeight(700)
                .fontColor($r('app.color.widget_primary'))
              Text(this.shortDate(this.projected.businessDate))
                .layoutWeight(1)
                .fontSize(10)
                .fontColor($r('app.color.widget_on_surface_variant'))
                .margin({ left: 4 })
              if (this.projected.todayCourses.length > 0) {
                Text(`${this.projected.todayCourses.length}`)
                  .fontSize(10)
                  .fontColor($r('app.color.widget_on_surface_variant'))
              }
            }
            .width('100%')
            .margin({ bottom: 6 })

            if (this.projected.todayCourses.length === 0) {
              Column() {
                Text(this.todayEmptyText())
                  .fontSize(12)
                  .fontColor($r('app.color.widget_on_surface_variant'))
                  .textAlign(TextAlign.Center)
                  .maxLines(2)
              }
              .width('100%')
              .layoutWeight(1)
              .justifyContent(FlexAlign.Center)
              .alignItems(HorizontalAlign.Center)
            } else {
              Column() {
                ForEach(
                  this.projected.todayCourses.slice(0, 2),
                  (course: DesktopWidgetOccurrence) => {
                    Row() {
                      Column()
                        .width(3)
                        .height(22)
                        .backgroundColor(courseAccentResource(this.projected.style.palette, course.courseName))
                        .borderRadius(1.5)
                      Column() {
                        Text(course.courseName)
                          .fontSize(11.5)
                          .fontWeight(500)
                          .fontColor(isCourseOngoing(course, Date.now())
                            ? $r('app.color.widget_on_primary_container')
                            : $r('app.color.widget_on_surface'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                        Text(this.subLabel(course))
                          .fontSize(9.5)
                          .fontColor(isCourseOngoing(course, Date.now())
                            ? $r('app.color.widget_primary')
                            : $r('app.color.widget_on_surface_variant'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                      }
                      .layoutWeight(1)
                      .margin({ left: 7 })
                      .alignItems(HorizontalAlign.Start)
                    }
                    .width('100%')
                    .backgroundColor(isCourseOngoing(course, Date.now())
                      ? $r('app.color.widget_primary_container')
                      : $r('app.color.widget_card'))
                    .borderRadius(10)
                    .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                    .margin({ bottom: 4 })
                  },
                  (course: DesktopWidgetOccurrence) => `today-${course.id}`,
                )
                if (this.projected.todayCourses.length > 2) {
                  Text(`还有 ${this.projected.todayCourses.length - 2} 门`)
                    .fontSize(9.5)
                    .fontColor($r('app.color.widget_on_surface_variant'))
                    .width('100%')
                    .textAlign(TextAlign.Center)
                }
              }
              .width('100%')
              .layoutWeight(1)
            }
          }
          .layoutWeight(1)
          .height('100%')

          Divider()
            .vertical(true)
            .strokeWidth(1)
            .color($r('app.color.widget_divider'))
            .height('100%')
            .margin({ left: 8, right: 8 })

          // Tomorrow column
          Column() {
            Row() {
              Text('明天')
                .fontSize(11.5)
                .fontWeight(700)
                .fontColor($r('app.color.widget_on_surface_variant'))
              Text(this.shortDate(this.projected.tomorrowDate))
                .layoutWeight(1)
                .fontSize(10)
                .fontColor($r('app.color.widget_on_surface_variant'))
                .margin({ left: 4 })
              if (this.projected.tomorrowCourses.length > 0) {
                Text(`${this.projected.tomorrowCourses.length}`)
                  .fontSize(10)
                  .fontColor($r('app.color.widget_on_surface_variant'))
              }
            }
            .width('100%')
            .margin({ bottom: 6 })

            if (this.projected.tomorrowCourses.length === 0) {
              Column() {
                Text('明天没有课哦')
                  .fontSize(12)
                  .fontColor($r('app.color.widget_on_surface_variant'))
                  .textAlign(TextAlign.Center)
                  .maxLines(2)
              }
              .width('100%')
              .layoutWeight(1)
              .justifyContent(FlexAlign.Center)
              .alignItems(HorizontalAlign.Center)
            } else {
              Column() {
                ForEach(
                  this.projected.tomorrowCourses.slice(0, 2),
                  (course: DesktopWidgetOccurrence) => {
                    Row() {
                      Column()
                        .width(3)
                        .height(22)
                        .backgroundColor(courseAccentResource(this.projected.style.palette, course.courseName))
                        .borderRadius(1.5)
                      Column() {
                        Text(course.courseName)
                          .fontSize(11.5)
                          .fontWeight(500)
                          .fontColor($r('app.color.widget_on_surface'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                        Text(this.subLabel(course))
                          .fontSize(9.5)
                          .fontColor($r('app.color.widget_on_surface_variant'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                      }
                      .layoutWeight(1)
                      .margin({ left: 7 })
                      .alignItems(HorizontalAlign.Start)
                    }
                    .width('100%')
                    .backgroundColor($r('app.color.widget_card'))
                    .borderRadius(10)
                    .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                    .margin({ bottom: 4 })
                  },
                  (course: DesktopWidgetOccurrence) => `tomorrow-${course.id}`,
                )
                if (this.projected.tomorrowCourses.length > 2) {
                  Text(`还有 ${this.projected.tomorrowCourses.length - 2} 门`)
                    .fontSize(9.5)
                    .fontColor($r('app.color.widget_on_surface_variant'))
                    .width('100%')
                    .textAlign(TextAlign.Center)
                }
              }
              .width('100%')
              .layoutWeight(1)
            }
          }
          .layoutWeight(1)
          .height('100%')
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .height('100%')
    .padding(14)
    }
    .width('100%')
    .height('100%')
    .borderRadius(20)
    .clip(true)
    .onClick(() => openDesktopWidgetTarget(this, SCHEDULE_TARGET_ID))
  }
}
